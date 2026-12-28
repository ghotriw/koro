//! Speech of Koro: Phonon, which speaks a text, and speech-align, which finds the words of a text in a recording.

mod align;
mod phonon;
mod words;

use std::ops::ControlFlow;

pub use align::{Aligner, WordInRecording};
pub use koro_book::TimedWord;
pub use phonon::{Phonon, SAMPLE_RATE, UNITS, Unit, speeds};

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("Phonon: {0}")]
    Phonon(String),
    /// No engine here has it.
    #[error("no voice {0}")]
    Voice(String),
    #[error(transparent)]
    Align(#[from] speech_align::Error),
    /// The caller asked to stop.
    #[error("cancelled")]
    Cancelled,
}

/// What a callback answers: whether to go on.
pub type Flow = ControlFlow<()>;

/// An engine that speaks. Its sound is mono, with `SAMPLE_RATE` samples a second.
pub trait Speaker: Send {
    /// Speaks `text` until its end or until `give` breaks. The name of a voice begins with that of its engine: `phonon:Teddy`.
    /// Speed 1 is the engine's own, and another one the nearest it can do.
    fn speak(&mut self, text: &str, voice: &str, speed: f64, give: &mut dyn FnMut(Speech) -> Flow)
    -> Result<(), Error>;
}

/// What an engine gives while it speaks, in order.
#[derive(Debug, Clone, PartialEq)]
pub enum Speech<'a> {
    /// Sound right after the one before it.
    Sound(&'a [f32]),
    /// All sound of the text up to `end`, a UTF-16 offset, is given. Speech can stop here and go on from `end` in another
    /// call. The times count from the start of the call.
    Group { end: u32, words: Vec<TimedWord> },
}
