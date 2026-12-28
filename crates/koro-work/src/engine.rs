//! The engine that speaks, for the player and later for the jobs.

use std::ops::ControlFlow;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Mutex, PoisonError, TryLockError};

use koro_playback::{Spoken, Stop};
use koro_speech::{Error, Phonon, Speaker, Speech, UNITS, Unit};

// The buffer counts the samples of the engine.
const _: () = assert!(koro_playback::SAMPLE_RATE == koro_speech::SAMPLE_RATE as usize);

/// The engines there are, by the names their voices begin with. The model of each is in a folder of that name.
pub(crate) const ENGINES: [&str; 1] = ["phonon"];

type Load = Box<dyn Fn(&str, Unit) -> Result<Box<dyn Speaker>, Error> + Send + Sync>;

/// One engine at a time, which is loaded when it is needed first.
pub struct SpeechEngine {
    load: Load,
    /// What it can compute on, the best one first.
    units: &'static [Unit],
    /// The one it uses. One that failed where the next one did not is not tried again until the app starts anew.
    unit: AtomicUsize,
    /// A call takes it out, so one that breaks off or fails leaves none, and the next one loads it anew.
    loaded: Mutex<Option<Loaded>>,
    /// The player wants speech, also while nothing is made for it at this moment.
    is_wanted: AtomicBool,
}

struct Loaded {
    name: String,
    unit: Unit,
    speaker: Box<dyn Speaker>,
}

impl SpeechEngine {
    pub fn new(
        units: &'static [Unit],
        load: impl Fn(&str, Unit) -> Result<Box<dyn Speaker>, Error> + Send + Sync + 'static,
    ) -> Self {
        let (loaded, is_wanted) = (Mutex::default(), AtomicBool::new(false));
        Self { load: Box::new(load), units, unit: AtomicUsize::new(0), loaded, is_wanted }
    }

    /// With the models in the folder `models`.
    pub fn of(models: PathBuf) -> Self {
        Self::new(UNITS, move |name, unit| match name {
            "phonon" => Ok(Box::new(Phonon::load(&models.join(name), unit)?)),
            _ => Err(Error::Voice(name.into())),
        })
    }

    /// Speaks what the command `number` is for into its buffer, until enough is there, the text is over or the command has
    /// ended. One call waits for the other. Where the engine fails, it goes on with the next unit from the last whole group on:
    /// iOS can refuse the Neural Engine once the screen is locked.
    pub fn make(&self, number: u64, spoken: &Spoken) -> Result<(), Error> {
        let mut loaded = self.loaded.lock().unwrap_or_else(PoisonError::into_inner);
        let mut unit = self.unit.load(Ordering::Relaxed);
        loop {
            let result = self.speak(self.units[unit], &mut loaded, number, spoken);
            if let Ok(true) = result {
                self.unit.store(unit, Ordering::Relaxed);
            }
            if result.is_ok() || unit + 1 == self.units.len() || !spoken.buffer().begin_again(number) {
                return result.map(|_| ());
            }
            unit += 1;
        }
    }

    /// Says whether it spoke anything: the command can have ended before, and then nobody knows whether the unit can.
    fn speak(&self, unit: Unit, loaded: &mut Option<Loaded>, number: u64, spoken: &Spoken) -> Result<bool, Error> {
        if spoken.text_for(number).is_none() {
            return Ok(false);
        }
        let voice = &spoken.speech.voice;
        let name = voice.split(':').next().unwrap_or_default();
        let mut speaker = match loaded.take() {
            Some(there) if there.name == name && there.unit == unit => there.speaker,
            other => {
                // Never two in memory.
                drop(other);
                (self.load)(name, unit)?
            }
        };
        let mut has_spoken = false;
        // Loading takes seconds, and the command can have ended meanwhile.
        if let Some(text) = spoken.text_for(number) {
            speaker.speak(text, voice, spoken.speech.speed, &mut |given| {
                has_spoken |= matches!(given, Speech::Group { .. });
                flow(give(number, spoken, given))
            })?;
        }
        *loaded = Some(Loaded { name: name.into(), unit, speaker });
        Ok(has_spoken)
    }

    /// Lets the model go. False while it speaks or somebody wants to listen.
    pub fn unload(&self) -> bool {
        self.free_for(|| ()).is_some()
    }

    /// Told by the player after every event.
    pub fn set_wanted(&self, is_wanted: bool) {
        self.is_wanted.store(is_wanted, Ordering::Relaxed);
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

fn give(number: u64, spoken: &Spoken, given: Speech) -> Result<(), Stop> {
    match given {
        Speech::Sound(samples) => spoken.buffer().add(number, samples),
        Speech::Group { end, words } => spoken.buffer().complete(number, end, words),
    }
}

fn flow(result: Result<(), Stop>) -> ControlFlow<()> {
    if result.is_ok() { ControlFlow::Continue(()) } else { ControlFlow::Break(()) }
}
