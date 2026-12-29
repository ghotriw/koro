//! The engine that speaks, for the player and for the jobs.

use std::ops::Range;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Mutex, PoisonError, TryLockError};

use koro_library::{Speech as Voiced, Uuid};
use koro_playback::Spoken;
use koro_speech::{Align, Aligner, Error, Flow, Phonon, Speaker, Speech, UNITS, Unit, WordInRecording};

// The buffer counts the samples of the engine.
const _: () = assert!(koro_playback::SAMPLE_RATE == koro_speech::SAMPLE_RATE as usize);

/// The engines there are, by the names their voices begin with. The model of each is in a folder of that name.
pub(crate) const ENGINES: [&str; 1] = ["phonon"];
/// The model that finds the words of a text in a recording.
pub(crate) const ALIGNER: &str = "aligner";
const ALIGNER_FILE: &str = if cfg!(target_vendor = "apple") { "conformer.mlmodelc" } else { "conformer.onnx" };

type Load = Box<dyn Fn(&str, Unit) -> Result<Box<dyn Speaker>, Error> + Send + Sync>;
type LoadAligner = Box<dyn Fn() -> Result<Box<dyn Align>, Error> + Send + Sync>;

/// One model at a time, an engine that speaks or the aligner, which is loaded when it is needed first.
pub struct SpeechEngine {
    load: Load,
    load_aligner: LoadAligner,
    /// What it can compute on, the best one first.
    units: &'static [Unit],
    /// The one it uses. One that failed where the next one did not is not tried again until the app starts anew.
    unit: AtomicUsize,
    /// A call takes it out, so one that breaks off or fails leaves none, and the next one loads it anew.
    loaded: Mutex<Option<Loaded>>,
    /// The player wants speech, also while nothing is made for it at this moment.
    is_wanted: AtomicBool,
    /// The entry whose chosen file the user waits to hear.
    awaited: Mutex<Option<Uuid>>,
}

enum Loaded {
    Speaker { name: String, unit: Unit, speaker: Box<dyn Speaker> },
    Aligner(Box<dyn Align>),
}

impl SpeechEngine {
    pub fn new(
        units: &'static [Unit],
        load: impl Fn(&str, Unit) -> Result<Box<dyn Speaker>, Error> + Send + Sync + 'static,
    ) -> Self {
        let (loaded, is_wanted) = (Mutex::default(), AtomicBool::new(false));
        let load_aligner: LoadAligner = Box::new(|| Err(Error::Voice(ALIGNER.into())));
        Self {
            load: Box::new(load),
            load_aligner,
            units,
            unit: AtomicUsize::new(0),
            loaded,
            is_wanted,
            awaited: Mutex::default(),
        }
    }

    pub fn with_aligner(mut self, load: impl Fn() -> Result<Box<dyn Align>, Error> + Send + Sync + 'static) -> Self {
        self.load_aligner = Box::new(load);
        self
    }

    /// With the models in the folder `models`.
    pub fn of(models: PathBuf) -> Self {
        let aligner = models.join(ALIGNER).join(ALIGNER_FILE);
        let speakers = Self::new(UNITS, move |name, unit| match name {
            "phonon" => Ok(Box::new(Phonon::load(&models.join(name), unit)?)),
            _ => Err(Error::Voice(name.into())),
        });
        speakers.with_aligner(move || Ok(Box::new(Aligner::load(&aligner)?)))
    }

    /// Speaks what the command `number` is for into its buffer, until enough is there, the text is over or the command has
    /// ended. One call waits for the other.
    pub fn make(&self, number: u64, spoken: &Spoken) -> Result<(), Error> {
        self.speak(&spoken.speech, &mut Heard { number, spoken })
    }

    /// Speaks what `listener` wants to hear, until it has enough. Where the engine fails, it goes on with the next unit from the last whole
    /// group on: iOS can refuse the Neural Engine once the screen is locked.
    pub(crate) fn speak(&self, speech: &Voiced, listener: &mut dyn Listener) -> Result<(), Error> {
        let mut loaded = self.loaded.lock().unwrap_or_else(PoisonError::into_inner);
        let mut unit = self.unit.load(Ordering::Relaxed);
        loop {
            let result = self.speak_on(self.units[unit], &mut loaded, speech, listener);
            if let Ok(true) = result {
                self.unit.store(unit, Ordering::Relaxed);
            }
            if result.is_ok() || unit + 1 == self.units.len() || !listener.begin_again() {
                return result.map(|_| ());
            }
            unit += 1;
        }
    }

    /// Says whether it spoke anything: nobody may want to hear it any more, and then nobody knows whether the unit can.
    fn speak_on(
        &self,
        unit: Unit,
        loaded: &mut Option<Loaded>,
        speech: &Voiced,
        listener: &mut dyn Listener,
    ) -> Result<bool, Error> {
        if listener.text().is_none() {
            return Ok(false);
        }
        let name = engine_of(&speech.voice);
        let mut speaker = match loaded.take() {
            Some(Loaded::Speaker { name: there, unit: on, speaker }) if there == name && on == unit => speaker,
            other => {
                // Never two in memory.
                drop(other);
                (self.load)(name, unit)?
            }
        };
        let mut has_spoken = false;
        // Loading takes seconds, and the listener can be gone meanwhile.
        if let Some(text) = listener.text() {
            speaker.speak(&text, &speech.voice, speech.speed, &mut |given| {
                has_spoken |= matches!(given, Speech::Group { .. });
                listener.give(given)
            })?;
        }
        *loaded = Some(Loaded::Speaker { name: name.into(), unit, speaker });
        Ok(has_spoken)
    }

    /// Finds the words of a text in a recording, as `Align::align` says. `progress` is asked before the model is loaded and after it too,
    /// with 0 seconds.
    pub(crate) fn align(
        &self,
        recording: &Path,
        text: &str,
        ignored: &[Range<f64>],
        progress: &mut dyn FnMut(f64) -> Flow,
    ) -> Result<Vec<WordInRecording>, Error> {
        let mut loaded = self.loaded.lock().unwrap_or_else(PoisonError::into_inner);
        if progress(0.0).is_break() {
            return Err(Error::Cancelled);
        }
        let mut aligner = match loaded.take() {
            Some(Loaded::Aligner(aligner)) => aligner,
            other => {
                // Never two in memory.
                drop(other);
                (self.load_aligner)()?
            }
        };
        let result = if progress(0.0).is_break() {
            Err(Error::Cancelled)
        } else {
            aligner.align(recording, text, ignored, progress)
        };
        if matches!(result, Ok(_) | Err(Error::Cancelled)) {
            *loaded = Some(Loaded::Aligner(aligner));
        }
        result
    }

    /// Lets the model go. False while it speaks or somebody wants to listen.
    pub fn unload(&self) -> bool {
        self.free_for(|| ()).is_some()
    }

    /// Whether somebody wants to listen. The jobs leave the engine to them.
    pub(crate) fn is_wanted(&self) -> bool {
        self.is_wanted.load(Ordering::Relaxed)
    }

    /// Told by the player after every event.
    pub fn set_wanted(&self, is_wanted: bool) {
        self.is_wanted.store(is_wanted, Ordering::Relaxed);
    }

    pub(crate) fn awaited(&self) -> Option<Uuid> {
        *self.awaited.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Told by the player after every event: its job goes before all others for as long as the user waits.
    pub fn set_awaited(&self, entry: Option<Uuid>) {
        *self.awaited.lock().unwrap_or_else(PoisonError::into_inner) = entry;
    }

    /// Lets the model go and keeps everybody from loading one while `work` runs. None, and nothing is done, while it speaks or
    /// somebody wants to listen.
    pub(crate) fn free_for<R>(&self, work: impl FnOnce() -> R) -> Option<R> {
        let mut loaded = match self.loaded.try_lock() {
            Ok(loaded) => loaded,
            Err(TryLockError::Poisoned(loaded)) => loaded.into_inner(),
            Err(TryLockError::WouldBlock) => return None,
        };
        if self.is_wanted.load(Ordering::Relaxed) {
            return None;
        }
        *loaded = None;
        Some(work())
    }

    /// The same, but waits until nobody speaks, whoever wants to listen: a call of `make` later, which then loads the model anew.
    /// The engine reads the files of its model also after it was loaded, such as another voice.
    pub(crate) fn wait_free_for<R>(&self, work: impl FnOnce() -> R) -> R {
        let mut loaded = self.loaded.lock().unwrap_or_else(PoisonError::into_inner);
        *loaded = None;
        work()
    }
}

/// The engine that has the voice.
pub(crate) fn engine_of(voice: &str) -> &str {
    voice.split(':').next().unwrap_or_default()
}

/// Who the engine speaks to.
pub(crate) trait Listener {
    /// What to speak now, from the last whole group on; none when nobody wants to hear it any more.
    fn text(&self) -> Option<String>;
    fn give(&mut self, given: Speech) -> Flow;
    /// The engine has failed, and another one speaks from the last whole group on. False when there is nothing left to speak.
    fn begin_again(&mut self) -> bool;
}

/// The player, which wants to hear the command `number`.
struct Heard<'a> {
    number: u64,
    spoken: &'a Spoken,
}

impl Listener for Heard<'_> {
    fn text(&self) -> Option<String> {
        self.spoken.text_for(self.number).map(str::to_owned)
    }

    fn give(&mut self, given: Speech) -> Flow {
        let mut buffer = self.spoken.buffer();
        let result = match given {
            Speech::Sound(samples) => buffer.add(self.number, samples),
            Speech::Early(word) => buffer.early(self.number, word),
            Speech::Group { end, words } => buffer.complete(self.number, end, words),
        };
        if result.is_ok() { Flow::Continue(()) } else { Flow::Break(()) }
    }

    fn begin_again(&mut self) -> bool {
        self.spoken.buffer().begin_again(self.number)
    }
}
