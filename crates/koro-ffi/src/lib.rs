//! What the apps see of the core. Every call here blocks the thread it is made on: call from a background thread. It
//! holds no lock while it calls the app back.

mod library;

use std::ops::{ControlFlow, Deref, DerefMut};
use std::path::Path;
use std::sync::{Arc, Mutex, PoisonError};

use koro_speech::{Flow, Speech};

uniffi::setup_scaffolding!();

/// Samples in the first block of a call, which is short for a quick start, and in the largest. Each is up to twice the one
/// before it: while that one plays, a phone that speaks twice as fast as real time makes the next.
const FIRST_BLOCK: usize = 1_920;
const BLOCK: usize = 12_000;

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum CoreError {
    #[error("cancelled")]
    Cancelled,
    /// Another call uses the engine, perhaps the one this call was made from.
    #[error("busy")]
    Busy,
    /// Not `message`: Kotlin's exceptions have one already.
    #[error("{reason}")]
    Failed { reason: String },
}

impl From<koro_speech::Error> for CoreError {
    fn from(error: koro_speech::Error) -> Self {
        match error {
            koro_speech::Error::Cancelled => Self::Cancelled,
            other => Self::Failed { reason: other.to_string() },
        }
    }
}

/// A word that is spoken. Offsets are in UTF-16 units of the text, times in seconds.
#[derive(uniffi::Record)]
pub struct TimedWord {
    pub start_offset: u32,
    pub end_offset: u32,
    pub start: f64,
    pub end: f64,
}

impl From<koro_speech::TimedWord> for TimedWord {
    fn from(word: koro_speech::TimedWord) -> Self {
        Self { start_offset: word.start_offset, end_offset: word.end_offset, start: word.start, end: word.end }
    }
}

/// Gets the speech while it is made, on the thread of the call. Every answer says whether to go on.
#[uniffi::export(with_foreign)]
pub trait SpeechListener: Send + Sync {
    /// Sound right after the one before it: mono, 24 kHz, 32-bit floats, little-endian.
    fn sound(&self, samples: Vec<u8>) -> bool;
    /// All sound of the text up to `end` is given.
    fn group(&self, end: u32, words: Vec<TimedWord>) -> bool;
}

/// Phonon. It does one call at a time; another one meanwhile is `Busy`.
#[derive(uniffi::Object)]
pub struct Phonon(Engine<koro_speech::Phonon>);

#[uniffi::export]
impl Phonon {
    #[uniffi::constructor]
    pub fn new(model: String) -> Result<Self, CoreError> {
        Ok(Self(Engine::new(koro_speech::Phonon::load(Path::new(&model))?)))
    }

    /// Speaks `text` until its end or until the listener stops it. `duration_delta` is the speed: 0 is the model's own,
    /// less is faster, from -0.4 to 0.4.
    pub fn speak(
        &self,
        text: String,
        voice: String,
        duration_delta: f32,
        listener: Arc<dyn SpeechListener>,
    ) -> Result<(), CoreError> {
        let mut blocks = Blocks { waiting: Vec::new(), size: FIRST_BLOCK };
        let mut phonon = self.0.take()?;
        phonon.set_voice(&voice)?;
        phonon.set_duration_delta(duration_delta)?;
        phonon.speak(&text, |speech| match speech {
            Speech::Sound(samples) => blocks.add(samples, &*listener),
            Speech::Group { end, words } => {
                blocks.flush(&*listener)?;
                flow(listener.group(end, words.into_iter().map(Into::into).collect()))
            }
        })?;
        Ok(())
    }
}

/// An engine for one call at a time. The call takes it out, so no lock is held while the app is called back.
struct Engine<T>(Mutex<Option<T>>);

impl<T> Engine<T> {
    fn new(engine: T) -> Self {
        Self(Mutex::new(Some(engine)))
    }

    fn take(&self) -> Result<Taken<'_, T>, CoreError> {
        let engine = self.0.lock().unwrap_or_else(PoisonError::into_inner).take().ok_or(CoreError::Busy)?;
        Ok(Taken { home: self, engine: Some(engine) })
    }
}

/// Goes back when the call ends, however it ends.
struct Taken<'a, T> {
    home: &'a Engine<T>,
    engine: Option<T>,
}

impl<T> Deref for Taken<'_, T> {
    type Target = T;
    fn deref(&self) -> &T {
        self.engine.as_ref().expect("it is here until the drop")
    }
}

impl<T> DerefMut for Taken<'_, T> {
    fn deref_mut(&mut self) -> &mut T {
        self.engine.as_mut().expect("it is here until the drop")
    }
}

impl<T> Drop for Taken<'_, T> {
    fn drop(&mut self) {
        *self.home.0.lock().unwrap_or_else(PoisonError::into_inner) = self.engine.take();
    }
}

/// Gathers sound, so that the apps are not called for every frame.
struct Blocks {
    waiting: Vec<u8>,
    /// Samples of the next block.
    size: usize,
}

impl Blocks {
    fn add(&mut self, samples: &[f32], listener: &dyn SpeechListener) -> Flow {
        self.waiting.extend(samples.iter().flat_map(|sample| sample.to_le_bytes()));
        if self.waiting.len() >= self.size * 4 { self.flush(listener) } else { Flow::Continue(()) }
    }

    fn flush(&mut self, listener: &dyn SpeechListener) -> Flow {
        if self.waiting.is_empty() {
            return Flow::Continue(());
        }
        self.size = (self.size * 2).min(BLOCK);
        flow(listener.sound(std::mem::take(&mut self.waiting)))
    }
}

/// A word of the text, and whether the recording says it.
#[derive(uniffi::Record)]
pub struct WordInRecording {
    pub word: TimedWord,
    pub spoken: bool,
}

#[uniffi::export(with_foreign)]
pub trait AlignmentListener: Send + Sync {
    /// The seconds of the recording heard so far. The answer says whether to go on.
    fn heard(&self, seconds: f64) -> bool;
}

/// Finds the words of a text in a recording. It does one call at a time; another one meanwhile is `Busy`.
#[derive(uniffi::Object)]
pub struct Aligner(Engine<koro_speech::Aligner>);

#[uniffi::export]
impl Aligner {
    #[uniffi::constructor]
    pub fn new(model: String) -> Result<Self, CoreError> {
        Ok(Self(Engine::new(koro_speech::Aligner::load(Path::new(&model))?)))
    }

    pub fn align(
        &self,
        recording: String,
        text: String,
        listener: Arc<dyn AlignmentListener>,
    ) -> Result<Vec<WordInRecording>, CoreError> {
        let mut aligner = self.0.take()?;
        let words = aligner.align(Path::new(&recording), &text, |seconds| flow(listener.heard(seconds)))?;
        Ok(words.into_iter().map(|found| WordInRecording { word: found.word.into(), spoken: found.spoken }).collect())
    }
}

fn flow(goes_on: bool) -> Flow {
    if goes_on { ControlFlow::Continue(()) } else { ControlFlow::Break(()) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Default)]
    struct Sizes(Mutex<Vec<usize>>);

    impl SpeechListener for Sizes {
        fn sound(&self, samples: Vec<u8>) -> bool {
            self.0.lock().unwrap().push(samples.len() / 4);
            true
        }
        fn group(&self, _end: u32, _words: Vec<TimedWord>) -> bool {
            true
        }
    }

    #[test]
    fn an_engine_in_use_is_busy_and_comes_back() {
        let engine = Engine::new(1);
        let taken = engine.take().unwrap();
        assert!(matches!(engine.take(), Err(CoreError::Busy)));
        drop(taken);
        let failed = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            *engine.take().unwrap() = 2;
            let _taken = engine.take().unwrap();
            panic!("in a call");
        }));
        assert!(failed.is_err());
        assert_eq!(*engine.take().unwrap(), 2);
    }

    #[test]
    fn blocks_grow_from_a_short_one() {
        let (sizes, mut blocks) = (Sizes::default(), Blocks { waiting: Vec::new(), size: FIRST_BLOCK });
        for _ in 0..20 {
            assert!(blocks.add(&[0.0; 1_920], &sizes).is_continue());
        }
        assert!(blocks.flush(&sizes).is_continue());
        let sizes = sizes.0.into_inner().unwrap();
        assert_eq!(sizes[..4], [1_920, 3_840, 7_680, 13_440]);
        assert_eq!(sizes.iter().sum::<usize>(), 20 * 1_920);
    }
}
