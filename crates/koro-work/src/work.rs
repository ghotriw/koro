//! Does the jobs: which is next, what interrupts it, and what goes on. The library keeps them, and the app encodes the sound.

use std::cell::Cell;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, MutexGuard, PoisonError, TryLockError};

use koro_library::{Error, Job, JobFailure, JobInput, Library, Made, Result, TimedWord, Uuid};
use koro_playback::{SAMPLE_RATE, text_from};
use koro_speech::{Flow, Speech};

use crate::engine::Listener;
use crate::models::Models;

/// What the work needs of the system. It is called on the thread of `Work::work`. The engine is busy meanwhile, so nothing here waits for a model
/// that is installed or deleted: that waits for the engine.
pub trait Tools {
    /// Bytes on the device; none when it does not say.
    fn free_space(&self) -> Option<u64>;
    /// Begins a file of mono speech, 24 kHz, encoded with 64 kbit/s.
    fn encoder(&self, file: &Path) -> Result<Box<dyn Encoder>, String>;
    /// For the screen, once for each percent.
    fn progress(&self, entry: Uuid, percent: u8);
}

/// A file that is being encoded. It can rest for hours between two calls.
pub trait Encoder: Send {
    fn append(&mut self, samples: &[f32]) -> Result<(), String>;
    /// The file is whole then.
    fn finish(&mut self) -> Result<(), String>;
    /// Nobody wants it any more. Its file is removed after this.
    fn cancel(&mut self);
}

/// How far a job is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum JobState {
    /// Its turn comes, or it goes on after the user has listened.
    Waiting,
    Working {
        percent: u8,
    },
    /// The model of its voice is not here. The others go on.
    NoModel,
    Failed(JobFailure),
}

/// Speech is some megabytes at most until its group ends. More is an error of the engine, in seconds.
const LONGEST_GROUP: usize = 120;
/// Of the file, with its container.
const BYTES_PER_HOUR: f64 = 29_000_000.0;
/// What the estimate may be off by.
const MARGIN: f64 = 1.5;
/// Until something was made here.
const CHARACTERS_PER_SECOND: f64 = 15.0;

/// One for the process.
#[derive(Default)]
pub struct Work {
    /// The app is in the background, where it cannot work.
    is_paused: AtomicBool,
    /// Held as long as a call works. What was interrupted waits here to go on, one at most.
    unfinished: Mutex<Option<Making>>,
    /// The job and its percent.
    running: Mutex<Option<(Uuid, u8)>>,
}

impl Work {
    /// Does the next job, or goes on with the one that was interrupted, until it is made, has failed, or something else comes first. True: call it again.
    /// False: there is nothing to do now. It is worth another call when the library tells of a job, a model came, nobody wants to listen
    /// any more, or the app is back from the background.
    ///
    /// While another call works this one does nothing. An error is one of the library, and no job knows of it.
    pub fn work(&self, library: &Library, models: &Models, tools: &dyn Tools) -> Result<bool> {
        let mut unfinished = match self.unfinished.try_lock() {
            Ok(unfinished) => unfinished,
            Err(TryLockError::Poisoned(unfinished)) => unfinished.into_inner(),
            Err(TryLockError::WouldBlock) => return Ok(false),
        };
        // Before anything is read: what changes from now on is seen by the job.
        let stored = Cell::new(library.stored_changes());
        let turn = Turn { work: self, library, models, tools, stored };
        if let Some(making) = unfinished.take_if(|making| !turn.fits(&making.input)) {
            making.cancel();
        }
        if turn.has_to_rest() {
            return Ok(false);
        }
        let Some(job) = turn.next(unfinished.as_ref().map(|making| making.input.job))? else { return Ok(false) };
        let going_on = unfinished.take_if(|making| making.input.job == job.id);
        if let Some(other) = unfinished.take() {
            other.cancel();
        }
        let result = turn.run(&job, going_on);
        *lock(&self.running) = None;
        match result {
            Ok(None) => Ok(true),
            Ok(Some(making)) => {
                *unfinished = Some(making);
                Ok(!turn.has_to_rest())
            }
            // When it was tried with something else than it would begin with now, it is looked at anew.
            Err(Failed { tried, failure }) => {
                library.fail_job(job.id, tried.as_deref(), failure, &turn.versions()).map(|_| true)
            }
        }
    }

    /// In the background nothing is done. What runs stops soon, and goes on later.
    pub fn set_paused(&self, is_paused: bool) {
        self.is_paused.store(is_paused, Ordering::Relaxed);
    }

    pub fn state(&self, job: &Job, models: &Models) -> JobState {
        if let Some(failure) = &job.failure {
            return JobState::Failed(failure.clone());
        }
        match *lock(&self.running) {
            Some((id, percent)) if id == job.id => JobState::Working { percent },
            _ if job.voice.as_ref().is_some_and(|voice| !models.can_speak(voice)) => JobState::NoModel,
            _ => JobState::Waiting,
        }
    }
}

/// One call of `work`.
struct Turn<'a> {
    work: &'a Work,
    library: &'a Library,
    models: &'a Models,
    tools: &'a dyn Tools,
    /// What the library had stored when it was looked at last.
    stored: Cell<u64>,
}

/// Why a job failed, and with what.
struct Failed {
    /// None when that could not be read.
    tried: Option<Box<JobInput>>,
    failure: JobFailure,
}

impl Failed {
    fn with(tried: &JobInput, failure: JobFailure) -> Self {
        Self { tried: Some(Box::new(tried.clone())), failure }
    }
}

/// Audio that is being made.
struct Making {
    input: JobInput,
    text: String,
    /// Of the text, in UTF-16 units.
    length: u32,
    /// Where the next group begins.
    next: u32,
    /// Samples the encoder has.
    written: usize,
    words: Vec<TimedWord>,
    encoder: Box<dyn Encoder>,
    file: PathBuf,
    /// It was interrupted. If the encoder did not bear that, the job starts over.
    goes_on: bool,
    is_ended: bool,
}

impl Making {
    fn cancel(mut self) {
        if !self.is_ended {
            self.encoder.cancel();
        }
        let _ = fs::remove_file(&self.file);
    }

    /// The encoder is called no more after this, also when it fails.
    fn finish(&mut self) -> Result<(), String> {
        self.is_ended = true;
        self.encoder.finish()
    }

    /// The rest has nothing in it that can be spoken.
    fn is_made(&self) -> bool {
        !text_from(&self.text, self.next).contains(char::is_alphanumeric)
    }
}

impl Turn<'_> {
    /// Somebody listens, or the app is in the background.
    fn has_to_rest(&self) -> bool {
        self.work.is_paused.load(Ordering::Relaxed) || self.models.engine().is_wanted()
    }

    fn versions(&self) -> impl Fn(&str) -> String {
        |voice| self.models.version_for(voice)
    }

    /// Whether the job would still begin with this, and can be done.
    fn fits(&self, input: &JobInput) -> bool {
        // What cannot be read now is asked again before anything is installed.
        self.models.can_speak(&input.speech.voice)
            && self.library.job_input(input.job, &self.versions()).map_or(true, |now| now.as_ref() == Some(input))
    }

    /// The first job that can be done. One that is no longer needed goes. The one that was `interrupted` still fits, and goes on unless one that
    /// was asked for by itself comes before it.
    fn next(&self, interrupted: Option<Uuid>) -> Result<Option<Job>> {
        let mut jobs = self.library.jobs()?;
        jobs.retain(|job| job.failure.is_none());
        let interrupted = interrupted.and_then(|id| jobs.iter().find(|job| job.id == id).cloned());
        for job in jobs {
            if interrupted.as_ref().is_some_and(|interrupted| interrupted.is_single || !job.is_single) {
                break;
            }
            match self.library.job_input(job.id, &self.versions()) {
                Ok(Some(input)) if !self.models.can_speak(&input.speech.voice) => {}
                // One that cannot be read is told by the job itself.
                Ok(Some(_)) | Err(_) => return Ok(Some(job)),
                Ok(None) => self.library.drop_job(job.id, &self.versions())?,
            }
        }
        Ok(interrupted)
    }

    /// Whether a job that was asked for by itself waits while another one runs.
    fn comes_first(&self, running: Uuid) -> bool {
        let jobs = self.library.jobs().unwrap_or_default();
        !jobs.iter().any(|job| job.id == running && job.is_single)
            && jobs.iter().filter(|job| job.is_single && job.failure.is_none()).any(|job| {
                let input = self.library.job_input(job.id, &self.versions());
                input.is_ok_and(|input| input.is_some_and(|input| self.models.can_speak(&input.speech.voice)))
            })
    }

    /// Makes the audio of the job. Gives back what was interrupted, and nothing when the job is done or has to be looked at anew.
    fn run(&self, job: &Job, going_on: Option<Making>) -> Result<Option<Making>, Failed> {
        let making = match going_on {
            Some(making) => making,
            None => match self.begin(job)? {
                Some(making) => making,
                None => return Ok(None),
            },
        };
        let needed = self.space_for(&making.input, making.length - making.next);
        let fails = |making: Making, failure| {
            let failed = Failed::with(&making.input, failure);
            making.cancel();
            Err(failed)
        };
        if self.lacks(needed) {
            return fails(making, JobFailure::NoSpace { needed });
        }
        let mut maker = Maker {
            turn: self,
            making,
            group: vec![],
            is_stopped: Cell::new(false),
            is_single: job.is_single,
            encoder_failed: None,
            told: None,
            call: Cell::default(),
        };
        let result = maker.make();
        let Maker { mut making, is_stopped, encoder_failed, .. } = maker;
        if !self.fits(&making.input) {
            making.cancel();
            return Ok(None);
        }
        let failed = match encoder_failed {
            None if is_stopped.get() && !making.is_made() => {
                making.goes_on = true;
                return Ok(Some(making));
            }
            None => match result {
                Err(reason) => return fails(making, JobFailure::Other(reason)),
                Ok(()) if making.words.is_empty() => return fails(making, JobFailure::NothingToSay),
                Ok(()) => making.finish().err(),
            },
            failed => failed,
        };
        match failed {
            None => self.install(making, needed),
            // It may be the interruption that it did not bear.
            Some(_) if making.goes_on && !self.lacks(needed) => {
                making.cancel();
                Ok(None)
            }
            Some(reason) => fails(making, self.failure(reason, needed)),
        }
    }

    /// None when the text has changed meanwhile.
    fn begin(&self, job: &Job) -> Result<Option<Making>, Failed> {
        let failed = |error: Error| Failed { tried: None, failure: JobFailure::Other(error.to_string()) };
        let Some(input) = self.library.job_input(job.id, &self.versions()).map_err(failed)? else { return Ok(None) };
        let Some((_, text)) = self.library.text(job.entry).map_err(failed)?.filter(|(text, _)| *text == input.text)
        else {
            return Ok(None);
        };
        if !text.contains(char::is_alphanumeric) {
            return Err(Failed::with(&input, JobFailure::NothingToSay));
        }
        let length = text.encode_utf16().count() as u32;
        let needed = self.space_for(&input, length);
        if self.lacks(needed) {
            return Err(Failed::with(&input, JobFailure::NoSpace { needed }));
        }
        let file = self.library.place_to_make(&format!("{}.m4a", job.id));
        // One of a run before that could not be removed.
        let _ = fs::remove_file(&file);
        let encoder = self.tools.encoder(&file).map_err(|reason| {
            let _ = fs::remove_file(&file);
            Failed::with(&input, self.failure(reason, needed))
        })?;
        let (next, written, words, goes_on, is_ended) = (0, 0, vec![], false, false);
        Ok(Some(Making { input, text, length, next, written, words, encoder, file, goes_on, is_ended }))
    }

    fn install(&self, making: Making, needed: u64) -> Result<Option<Making>, Failed> {
        let Making { input, words, file, .. } = making;
        let new = Made { file: file.clone(), words };
        // When it does not fit any more, the job is looked at anew.
        let result = self.library.finish_job(&input, new, &self.versions());
        let _ = fs::remove_file(&file);
        match result {
            Ok(_) => Ok(None),
            Err(error) if error.is_out_of_space() => Err(Failed::with(&input, JobFailure::NoSpace { needed })),
            Err(error) => Err(Failed::with(&input, JobFailure::Other(error.to_string()))),
        }
    }

    /// Bytes for so much of the text.
    fn space_for(&self, input: &JobInput, units: u32) -> u64 {
        let pace = self.library.speech_pace().ok().flatten().unwrap_or(CHARACTERS_PER_SECOND);
        let hours = f64::from(units) / (pace * input.speech.speed) / 3600.0;
        (hours * BYTES_PER_HOUR * MARGIN).ceil() as u64
    }

    fn lacks(&self, needed: u64) -> bool {
        self.tools.free_space().is_some_and(|free| free < needed)
    }

    /// The system says in its own words that the disk is full.
    fn failure(&self, reason: String, needed: u64) -> JobFailure {
        if self.lacks(needed) { JobFailure::NoSpace { needed } } else { JobFailure::Other(reason) }
    }
}

/// Takes what the engine gives.
struct Maker<'a> {
    turn: &'a Turn<'a>,
    making: Making,
    /// Sound whose group is not whole yet. Only then its words are known, and where to go on.
    group: Vec<f32>,
    /// Something else comes first, or the job is no longer needed.
    is_stopped: Cell<bool>,
    is_single: bool,
    encoder_failed: Option<String>,
    told: Option<u8>,
    /// Where the call of the engine begins in the text and in the sound.
    call: Cell<(u32, usize)>,
}

impl Maker<'_> {
    /// Until the text is made or something stops it.
    fn make(&mut self) -> Result<(), String> {
        self.tell();
        while !self.making.is_made() {
            let from = self.making.next;
            let speech = self.making.input.speech.clone();
            self.turn.models.engine().speak(&speech, self).map_err(|error| error.to_string())?;
            self.group.clear();
            if self.is_stopped.get() || self.encoder_failed.is_some() {
                return Ok(());
            }
            if self.making.next == from {
                return Err("the engine gave no speech".into());
            }
        }
        Ok(())
    }

    /// Asked at every block of sound: whoever wants to listen has the engine soon.
    fn has_to_stop(&self) -> bool {
        if !self.is_stopped.get() {
            let turn = self.turn;
            let stored = turn.library.stored_changes();
            let is_other = turn.stored.replace(stored) != stored;
            let has_to_stop = turn.has_to_rest()
                || is_other
                    && (!turn.fits(&self.making.input) || !self.is_single && turn.comes_first(self.making.input.job));
            self.is_stopped.set(has_to_stop);
        }
        self.is_stopped.get()
    }

    /// What the engine says counts from the start of its call.
    fn end_group(&mut self, end: u32, words: Vec<TimedWord>) -> Flow {
        let (offset, frame) = self.call.get();
        let time = frame as f64 / SAMPLE_RATE as f64;
        let making = &mut self.making;
        if offset + end <= making.next || offset + end > making.length {
            return Flow::Break(());
        }
        if let Err(reason) = making.encoder.append(&self.group) {
            self.encoder_failed = Some(reason);
            return Flow::Break(());
        }
        making.words.extend(words.into_iter().map(|word| TimedWord {
            start_offset: offset + word.start_offset,
            end_offset: offset + word.end_offset,
            start: time + word.start,
            end: time + word.end,
        }));
        making.next = offset + end;
        making.written += self.group.len();
        self.group.clear();
        self.tell();
        Flow::Continue(())
    }

    fn tell(&mut self) {
        let making = &self.making;
        let percent = (u64::from(making.next) * 100 / u64::from(making.length.max(1))) as u8;
        if self.told != Some(percent) {
            self.told = Some(percent);
            *lock(&self.turn.work.running) = Some((making.input.job, percent));
            self.turn.tools.progress(making.input.entry, percent);
        }
    }
}

impl Listener for Maker<'_> {
    fn text(&self) -> Option<String> {
        self.call.set((self.making.next, self.making.written));
        // The engine is ours from here on. Before that another model can have taken the place of this one, which the library does not tell.
        let input = &self.making.input;
        if self.turn.models.version_for(&input.speech.voice) != input.model_version {
            self.is_stopped.set(true);
        }
        let is_wanted = !self.making.is_made() && !self.has_to_stop();
        is_wanted.then(|| text_from(&self.making.text, self.making.next).to_owned())
    }

    fn give(&mut self, given: Speech) -> Flow {
        // A whole group is kept, whoever waits.
        if let Speech::Group { end, words } = given {
            self.end_group(end, words)?;
        } else if let Speech::Sound(samples) = given {
            if self.group.len() + samples.len() > LONGEST_GROUP * SAMPLE_RATE {
                return Flow::Break(());
            }
            self.group.extend_from_slice(samples);
        }
        if self.has_to_stop() { Flow::Break(()) } else { Flow::Continue(()) }
    }

    fn begin_again(&mut self) -> bool {
        self.group.clear();
        self.encoder_failed.is_none() && !self.is_stopped.get() && !self.making.is_made()
    }
}

fn lock<T>(value: &Mutex<T>) -> MutexGuard<'_, T> {
    value.lock().unwrap_or_else(PoisonError::into_inner)
}
