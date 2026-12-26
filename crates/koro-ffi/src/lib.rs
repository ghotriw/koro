//! What the apps see of the core. Every call here blocks: call from a background thread.

use std::ops::ControlFlow;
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

/// Phonon. Calls wait for each other.
#[derive(uniffi::Object)]
pub struct Phonon(Mutex<koro_speech::Phonon>);

#[uniffi::export]
impl Phonon {
    #[uniffi::constructor]
    pub fn new(model: String) -> Result<Self, CoreError> {
        Ok(Self(Mutex::new(koro_speech::Phonon::load(Path::new(&model))?)))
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
        // A panic in an earlier call leaves nothing half-done in the engine that the next one would read.
        let mut phonon = self.0.lock().unwrap_or_else(PoisonError::into_inner);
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

/// Finds the words of a text in a recording.
#[derive(uniffi::Object)]
pub struct Aligner(Mutex<koro_speech::Aligner>);

#[uniffi::export]
impl Aligner {
    #[uniffi::constructor]
    pub fn new(model: String) -> Result<Self, CoreError> {
        Ok(Self(Mutex::new(koro_speech::Aligner::load(Path::new(&model))?)))
    }

    pub fn align(
        &self,
        recording: String,
        text: String,
        listener: Arc<dyn AlignmentListener>,
    ) -> Result<Vec<WordInRecording>, CoreError> {
        let mut aligner = self.0.lock().unwrap_or_else(PoisonError::into_inner);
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
