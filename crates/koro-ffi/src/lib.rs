//! What the apps see of the core. Every call here blocks the thread it is made on: call from a background thread. It
//! holds no lock while it calls the app back.

mod library;
mod player;
mod speech;
mod sync;
mod work;

use std::ops::{ControlFlow, Deref, DerefMut};
use std::path::Path;
use std::sync::{Arc, Mutex, PoisonError};

use koro_book::TimedWord;
use koro_speech::{Align as _, Flow};

uniffi::setup_scaffolding!();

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

/// A word of a text and when it is spoken. Offsets are in UTF-16 units, times in seconds.
#[uniffi::remote(Record)]
pub struct TimedWord {
    pub start_offset: u32,
    pub end_offset: u32,
    pub start: f64,
    pub end: f64,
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
        let words = aligner.align(Path::new(&recording), &text, &[], &mut |seconds| flow(listener.heard(seconds)))?;
        Ok(words.into_iter().map(|found| WordInRecording { word: found.word, spoken: found.spoken }).collect())
    }
}

fn flow(goes_on: bool) -> Flow {
    if goes_on { ControlFlow::Continue(()) } else { ControlFlow::Break(()) }
}

#[cfg(test)]
mod tests {
    use super::*;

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
}
