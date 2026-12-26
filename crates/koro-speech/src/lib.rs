//! Speech of Koro: Phonon, which speaks a text, and speech-align, which finds the words of a text in a recording.

mod align;
mod phonon;
mod words;

use std::ops::ControlFlow;

pub use align::{Aligner, WordInRecording};
pub use phonon::{Phonon, SAMPLE_RATE, Speech};

/// A word that is spoken: its place in the text, in UTF-16 units, and its time in seconds.
#[derive(Debug, Clone, PartialEq)]
pub struct TimedWord {
    pub start_offset: u32,
    pub end_offset: u32,
    pub start: f64,
    pub end: f64,
}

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
