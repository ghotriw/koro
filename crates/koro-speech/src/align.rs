use std::ops::Range;
use std::path::Path;

use speech_align::{AlignOptions, FileAudio, Model, ModelOptions, SAMPLE_RATE, Status, align};

use crate::words::Utf16;
use crate::{Error, Flow, TimedWord};

/// A word of the text and whether the recording says it.
#[derive(Debug, Clone, PartialEq)]
pub struct WordInRecording {
    pub word: TimedWord,
    pub spoken: bool,
    /// How sure that is, from 0 to 1. None for a word the model cannot read: what it says of that is a guess.
    pub score: Option<f32>,
}

/// Finds the words of a text in a recording.
pub trait Align: Send {
    /// What is said in `ignored`, in seconds of the recording, is not listened to. `progress` gets the seconds heard so far, about once for
    /// ten of them.
    fn align(
        &mut self,
        recording: &Path,
        text: &str,
        ignored: &[Range<f64>],
        progress: &mut dyn FnMut(f64) -> Flow,
    ) -> Result<Vec<WordInRecording>, Error>;
}

/// The model of speech-align.
pub struct Aligner {
    model: Model,
}

impl Aligner {
    /// Loads an ONNX file, or a compiled Core ML model on Apple systems.
    pub fn load(model: &Path) -> Result<Self, Error> {
        Ok(Self { model: Model::load(model, &ModelOptions::default())? })
    }
}

impl Align for Aligner {
    fn align(
        &mut self,
        recording: &Path,
        text: &str,
        ignored: &[Range<f64>],
        progress: &mut dyn FnMut(f64) -> Flow,
    ) -> Result<Vec<WordInRecording>, Error> {
        let mut blocks = FileAudio::open(recording)?;
        let (mut samples, mut told, mut stopped) = (0, 0, false);
        let heard = self.model.emissions(std::iter::from_fn(|| {
            let mut block = blocks.next()?;
            if let Ok(block) = &mut block {
                silence(block, samples, ignored);
                samples += block.len();
            }
            if samples - told >= 10 * SAMPLE_RATE {
                told = samples;
                if progress(samples as f64 / SAMPLE_RATE as f64).is_break() {
                    stopped = true;
                    return Some(Err(std::io::Error::from(std::io::ErrorKind::Interrupted).into()));
                }
            }
            Some(block)
        }));
        if stopped {
            return Err(Error::Cancelled);
        }
        let mut utf16 = Utf16::new(text);
        let words = align(&heard?, text, &AlignOptions::default())?;
        Ok(words
            .into_iter()
            .map(|word| WordInRecording {
                word: TimedWord {
                    start_offset: utf16.offset(word.range.start),
                    end_offset: utf16.offset(word.range.end),
                    start: word.start.into(),
                    end: word.end.into(),
                },
                spoken: word.status != Status::NotSpoken,
                score: word.is_readable.then_some(word.score),
            })
            .collect())
    }
}

/// Mutes what is ignored in a block that begins at the sample `first`.
fn silence(block: &mut [f32], first: usize, ignored: &[Range<f64>]) {
    let place = |seconds: f64| ((seconds * SAMPLE_RATE as f64).round() as usize).saturating_sub(first).min(block.len());
    let ranges: Vec<_> = ignored.iter().map(|range| place(range.start)..place(range.end)).collect();
    for range in ranges {
        if !range.is_empty() {
            block[range].fill(0.0);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_is_ignored_is_silent_across_the_blocks() {
        let second = SAMPLE_RATE;
        let ignored = [0.5..1.25, 2.0..99.0, 3.0..2.0];
        let mut sound = vec![1.0; 3 * second];
        for (index, block) in sound.chunks_mut(second).enumerate() {
            silence(block, index * second, &ignored);
        }
        let loud: Vec<_> = sound.chunk_by(|a, b| a == b).map(|run| (run[0], run.len())).collect();
        assert_eq!(loud, [(1.0, second / 2), (0.0, second * 3 / 4), (1.0, second * 3 / 4), (0.0, second)]);
    }
}
