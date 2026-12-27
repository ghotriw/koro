//! Speech of Koro: Phonon, which speaks a text, and speech-align, which finds the words of a text in a recording.

mod align;
mod phonon;
mod words;

use std::ops::ControlFlow;

pub use align::{Aligner, WordInRecording};
pub use koro_book::TimedWord;
pub use phonon::{Phonon, SAMPLE_RATE, Speech};

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("Phonon: {0}")]
    Phonon(String),
    #[error(transparent)]
    Align(#[from] speech_align::Error),
    /// The caller asked to stop.
    #[error("cancelled")]
    Cancelled,
}

/// What a callback answers: whether to go on.
pub type Flow = ControlFlow<()>;
