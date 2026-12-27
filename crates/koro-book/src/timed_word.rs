//! A word with its time: what speech and alignment make, the library stores and the apps highlight.

use serde::{Deserialize, Serialize};

/// A word of a text and when it is spoken. Offsets in UTF-16, times in seconds.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(from = "(u32, u32, f64, f64)", into = "(u32, u32, f64, f64)")]
pub struct TimedWord {
    pub start_offset: u32,
    pub end_offset: u32,
    pub start: f64,
    pub end: f64,
}

impl From<(u32, u32, f64, f64)> for TimedWord {
    fn from((start_offset, end_offset, start, end): (u32, u32, f64, f64)) -> Self {
        Self { start_offset, end_offset, start, end }
    }
}

impl From<TimedWord> for (u32, u32, f64, f64) {
    fn from(word: TimedWord) -> Self {
        (word.start_offset, word.end_offset, word.start, word.end)
    }
}
