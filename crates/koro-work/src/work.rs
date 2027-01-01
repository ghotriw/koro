//! Does the jobs: which is next, what interrupts it, and what goes on. The library keeps them, and the app encodes the sound.

use std::cell::Cell;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, MutexGuard, PoisonError, TryLockError};

use koro_library::{
    Error, Job, JobFailure, JobInput, JobKind, JobTask, Library, Made, Recording, RecordingFormat, Result,
    Speech as Voiced, TimedWord, Uuid,
};
use koro_playback::{SAMPLE_RATE, text_from};
use koro_speech::{Flow, Speech};

use crate::engine::{ALIGNER, Listener, engine_of};
use crate::fit;
use crate::models::Models;

/// What the work needs of the system. It is called on the thread of `Work::work`. The engine is busy meanwhile, so nothing here waits for a model
/// that is installed or deleted: that waits for the engine.
pub trait Tools {
    /// Bytes on the device; none when it does not say.
    fn free_space(&self) -> Option<u64>;
    /// Begins a file of mono speech, 24 kHz, encoded with 48 kbit/s.
    fn encoder(&self, file: &Path) -> Result<Box<dyn Encoder>, String>;
    /// Begins the final file of a recording, `to`. One that already is what it is to be can be copied.
    fn converter(&self, from: &Path, to: &Path, conversion: &Conversion) -> Result<Box<dyn Converter>, String>;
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

/// How the audio of an entry is made of a recording.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Conversion {
    /// Seconds of its start to leave out.
    pub skip: f64,
    pub format: RecordingFormat,
}

/// A recording that is being converted, a piece with each call, so that the work can stop between two of them.
pub trait Converter {
    /// The length of the final file in seconds, as far as it is known.
    fn seconds(&self) -> f64;
    /// Bytes of the final file when it is a copy of the recording.
    fn copy_size(&self) -> Option<u64>;
    /// Converts some seconds more and says how much is done, 0 to 1. None once the file is whole.
    fn step(&mut self) -> Result<Option<f64>, String>;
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
    /// The model it needs is not here. The others go on.
    NoModel {
        model: String,
    },
    Failed(JobFailure),
}

/// Speech is some megabytes at most until its group ends. More is an error of the engine, in seconds.
const LONGEST_GROUP: usize = 120;
/// Of the file, with its container.
const BYTES_PER_HOUR: f64 = 22_000_000.0;
/// What the estimate may be off by.
const MARGIN: f64 = 1.5;
/// The part of the work on a recording that is its conversion. The rest listens to it.
const CONVERSION: f64 = 0.4;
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
        let turn = Turn { work: self, library, models, tools, stored, awaited: Cell::default() };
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

    /// The jobs `work` would do, though not always in this order: not those that failed or lack their model. Reads no texts, so one that is no longer needed can
    /// be among them until its turn comes.
    pub fn to_do(&self, library: &Library, models: &Models) -> Result<Vec<Job>> {
        let mut jobs = library.jobs()?;
        jobs.retain(|job| {
            job.failure.is_none()
                && match &job.voice {
                    Some(voice) => models.can_speak(voice),
                    None => job.kind == JobKind::Align && models.is_installed(ALIGNER),
                }
        });
        Ok(jobs)
    }

    pub fn state(&self, job: &Job, models: &Models) -> JobState {
        if let Some(failure) = &job.failure {
            return JobState::Failed(failure.clone());
        }
        match *lock(&self.running) {
            Some((id, percent)) if id == job.id => JobState::Working { percent },
            _ => {
                let model = match &job.voice {
                    Some(voice) => Some(engine_of(voice)),
                    None => (job.kind == JobKind::Align).then_some(ALIGNER),
                };
                match model.filter(|model| !models.is_installed(model)) {
                    Some(model) => JobState::NoModel { model: model.into() },
                    None => JobState::Waiting,
                }
            }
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
    /// The entry the user waited to hear then, as `Turn::awaited_now`.
    awaited: Cell<Option<Uuid>>,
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

/// Speech that is being made.
struct Making {
    input: JobInput,
    speech: Voiced,
    model_version: String,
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

    /// The entry whose recording the user waits to hear, once there is a model to align it.
    fn awaited_now(&self) -> Option<Uuid> {
        self.models.engine().awaited().filter(|_| self.models.is_installed(ALIGNER))
    }

    fn versions(&self) -> impl Fn(&str) -> String {
        |voice| self.models.version_for(voice)
    }

    /// Whether the job would still begin with this, and can be done.
    fn fits(&self, input: &JobInput) -> bool {
        // What cannot be read now is asked again before anything is installed.
        self.can_do(&input.task)
            && self.library.job_input(input.job, &self.versions()).map_or(true, |now| now.as_ref() == Some(input))
    }

    /// Its model is here.
    fn can_do(&self, task: &JobTask) -> bool {
        match task {
            JobTask::Speak { speech, .. } => self.models.can_speak(&speech.voice),
            JobTask::Align(_) => self.models.is_installed(ALIGNER),
        }
    }

    /// The first job that can be done. One that is no longer needed goes. The one that was `interrupted` still fits, and goes on unless one that
    /// was asked for by itself comes before it. What the user waits to hear comes before all.
    fn next(&self, interrupted: Option<Uuid>) -> Result<Option<Job>> {
        let mut jobs = self.library.jobs()?;
        jobs.retain(|job| job.failure.is_none());
        let interrupted = interrupted.and_then(|id| jobs.iter().find(|job| job.id == id).cloned());
        let awaited = self.awaited_now();
        jobs.sort_by_key(|job| Some(job.entry) != awaited);
        for job in jobs {
            if Some(job.entry) != awaited
                && interrupted.as_ref().is_some_and(|interrupted| interrupted.is_single || !job.is_single)
            {
                break;
            }
            match self.library.job_input(job.id, &self.versions()) {
                Ok(Some(input)) if !self.can_do(&input.task) => {}
                // One that cannot be read is told by the job itself.
                Ok(Some(_)) | Err(_) => return Ok(Some(job)),
                Ok(None) => self.library.drop_job(job.id, &self.versions())?,
            }
        }
        Ok(interrupted)
    }

    /// Whether another job waits that goes before the running one: that of the entry the user waits to hear, or one that was asked for by
    /// itself while a chapter of many runs.
    fn comes_first(&self, running: Uuid) -> bool {
        let jobs = self.library.jobs().unwrap_or_default();
        let awaited = self.awaited.get();
        let rank = |job: &Job| (Some(job.entry) == awaited, job.is_single);
        let Some(own) = jobs.iter().find(|job| job.id == running).map(rank) else { return false };
        jobs.iter().filter(|job| rank(job) > own && job.failure.is_none()).any(|job| {
            let input = self.library.job_input(job.id, &self.versions());
            input.is_ok_and(|input| input.is_some_and(|input| self.can_do(&input.task)))
        })
    }

    /// Asked all the time: whoever wants to listen has the engine soon.
    fn has_to_stop(&self, input: &JobInput) -> bool {
        let (stored, awaited) = (self.library.stored_changes(), self.awaited_now());
        let is_other = self.stored.replace(stored) != stored;
        let is_other = self.awaited.replace(awaited) != awaited || is_other;
        self.has_to_rest() || is_other && (!self.fits(input) || self.comes_first(input.job))
    }

    /// `share` is 0 to 1, and `told` the percent that was told last.
    fn tell(&self, input: &JobInput, share: f64, told: &mut Option<u8>) {
        let percent = (share.clamp(0.0, 1.0) * 100.0) as u8;
        if told.replace(percent) != Some(percent) {
            *lock(&self.work.running) = Some((input.job, percent));
            self.tools.progress(input.entry, percent);
        }
    }

    /// Makes the audio of the job. Gives back what was interrupted, and nothing when the job is done or has to be looked at anew.
    fn run(&self, job: &Job, going_on: Option<Making>) -> Result<Option<Making>, Failed> {
        let making = match going_on {
            Some(making) => making,
            None => {
                let failed = |error: Error| Failed { tried: None, failure: JobFailure::Other(error.to_string()) };
                let input = self.library.job_input(job.id, &self.versions()).map_err(failed)?;
                let making = match input {
                    Some(input) => match input.task.clone() {
                        JobTask::Align(recording) => {
                            return self.align(&input, &recording).map(|()| None);
                        }
                        JobTask::Speak { speech, model_version } => self.begin(input, speech, model_version)?,
                    },
                    None => None,
                };
                let Some(making) = making else { return Ok(None) };
                making
            }
        };
        let needed = self.space_for(&making.speech, making.length - making.next);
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
            None => self.install(&making.input, making.file, making.words, needed).map(|()| None),
            // It may be the interruption that it did not bear.
            Some(_) if making.goes_on && !self.lacks(needed) => {
                making.cancel();
                Ok(None)
            }
            Some(reason) => fails(making, self.failure(reason, needed)),
        }
    }

    /// None when the text has changed meanwhile.
    fn begin(&self, input: JobInput, speech: Voiced, model_version: String) -> Result<Option<Making>, Failed> {
        let failed = |error: Error| Failed { tried: None, failure: JobFailure::Other(error.to_string()) };
        let Some((_, text)) = self.library.text(input.entry).map_err(failed)?.filter(|(text, _)| *text == input.text)
        else {
            return Ok(None);
        };
        if !text.contains(char::is_alphanumeric) {
            return Err(Failed::with(&input, JobFailure::NothingToSay));
        }
        let length = text.encode_utf16().count() as u32;
        let needed = self.space_for(&speech, length);
        if self.lacks(needed) {
            return Err(Failed::with(&input, JobFailure::NoSpace { needed }));
        }
        let file = self.place_for(&input);
        let encoder = self.tools.encoder(&file).map_err(|reason| {
            let _ = fs::remove_file(&file);
            Failed::with(&input, self.failure(reason, needed))
        })?;
        let (next, written, words, goes_on, is_ended) = (0, 0, vec![], false, false);
        let making = Making {
            input,
            speech,
            model_version,
            text,
            length,
            next,
            written,
            words,
            encoder,
            file,
            goes_on,
            is_ended,
        };
        Ok(Some(making))
    }

    fn place_for(&self, input: &JobInput) -> PathBuf {
        let file = self.library.place_to_make(&format!("{}.m4a", input.job));
        // One of a run before that could not be removed.
        let _ = fs::remove_file(&file);
        file
    }

    /// Makes the audio of a recording: first the final file, then the words in it. When something else comes first it begins anew later.
    fn align(&self, input: &JobInput, recording: &Recording) -> Result<(), Failed> {
        let file = self.place_for(input);
        let result = self.convert_and_align(input, recording, &file);
        let _ = fs::remove_file(&file);
        match result {
            // The error can come of a change, such as another file that was chosen.
            Err(failed) if self.fits(input) => Err(failed),
            _ => Ok(()),
        }
    }

    fn convert_and_align(&self, input: &JobInput, recording: &Recording, file: &Path) -> Result<(), Failed> {
        let fails = |failure| Err(Failed::with(input, failure));
        let mut told = None;
        self.tell(input, 0.0, &mut told);
        let script = match self.library.script(input.entry) {
            // The job and the text were read one after the other, and the directives can have changed between.
            Ok(Some(script)) if script.source_hash == recording.source_hash => script,
            Ok(_) => return Ok(()),
            Err(Error::UnreadableText(error)) => return fails(JobFailure::Directives(error.to_string())),
            Err(error) => return fails(JobFailure::Other(error.to_string())),
        };
        if !script.text.contains(char::is_alphanumeric) {
            return fails(JobFailure::NothingToSay);
        }
        let conversion = Conversion { skip: script.skip, format: recording.format };
        let mut converter = match self.tools.converter(&self.library.chosen_file(recording), file, &conversion) {
            Ok(converter) => converter,
            Err(reason) => return fails(self.failure(reason, 0)),
        };
        let seconds = converter.seconds().max(0.0);
        let encoded = seconds * f64::from(recording.format.bit_rate) / 8.0;
        let needed = (converter.copy_size().map_or(encoded, |bytes| bytes as f64) * MARGIN).ceil() as u64;
        if self.lacks(needed) {
            converter.cancel();
            return fails(JobFailure::NoSpace { needed });
        }
        loop {
            if self.has_to_stop(input) {
                converter.cancel();
                return Ok(());
            }
            match converter.step() {
                Ok(Some(share)) => self.tell(input, share * CONVERSION, &mut told),
                Ok(None) => break,
                Err(reason) => return fails(self.failure(reason, needed)),
            }
        }
        let ignored: Vec<_> = script
            .ignored
            .iter()
            .map(|range| range.start / recording.format.tempo..range.end / recording.format.tempo)
            .collect();
        let found = self.models.engine().align(file, &script.text, &ignored, &mut |heard| {
            let share = if seconds > 0.0 { (heard / seconds).min(1.0) } else { 0.0 };
            self.tell(input, CONVERSION + share * (1.0 - CONVERSION), &mut told);
            if self.has_to_stop(input) { Flow::Break(()) } else { Flow::Continue(()) }
        });
        let found = match found {
            Ok(found) => found,
            Err(koro_speech::Error::Cancelled) => return Ok(()),
            Err(error) => return fails(JobFailure::Other(error.to_string())),
        };
        if !fit::fits(&found) {
            return fails(JobFailure::OtherRecording);
        }
        let words = found.into_iter().filter(|found| found.spoken).map(|found| found.word).collect();
        self.install(input, file.into(), words, needed)
    }

    /// When it does not fit any more, the job is looked at anew.
    fn install(&self, input: &JobInput, file: PathBuf, words: Vec<TimedWord>, needed: u64) -> Result<(), Failed> {
        let new = Made { file: file.clone(), words };
        let result = self.library.finish_job(input, new, &self.versions());
        let _ = fs::remove_file(&file);
        match result {
            Ok(_) => Ok(()),
            Err(error) if error.is_out_of_space() => Err(Failed::with(input, JobFailure::NoSpace { needed })),
            Err(error) => Err(Failed::with(input, JobFailure::Other(error.to_string()))),
        }
    }

    /// Bytes for so much of the text.
    fn space_for(&self, speech: &Voiced, units: u32) -> u64 {
        let pace = self.library.speech_pace().ok().flatten().unwrap_or(CHARACTERS_PER_SECOND);
        let hours = f64::from(units) / (pace * speech.speed) / 3600.0;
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
            let speech = self.making.speech.clone();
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

    /// Asked at every block of sound.
    fn has_to_stop(&self) -> bool {
        if !self.is_stopped.get() {
            self.is_stopped.set(self.turn.has_to_stop(&self.making.input));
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
        let share = f64::from(self.making.next) / f64::from(self.making.length.max(1));
        self.turn.tell(&self.making.input, share, &mut self.told);
    }
}

impl Listener for Maker<'_> {
    fn text(&self) -> Option<String> {
        self.call.set((self.making.next, self.making.written));
        // The engine is ours from here on. Before that another model can have taken the place of this one, which the library does not tell.
        if self.turn.models.version_for(&self.making.speech.voice) != self.making.model_version {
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
