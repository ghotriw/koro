use std::path::Path;

use speech_align::{AlignOptions, FileAudio, Model, ModelOptions, SAMPLE_RATE, Status, align};

use crate::words::Utf16;
use crate::{Error, Flow, TimedWord};

/// A word of the text and whether the recording says it.
#[derive(Debug, Clone, PartialEq)]
pub struct WordInRecording {
    pub word: TimedWord,
    pub spoken: bool,
}

/// Finds the words of a text in a recording.
pub struct Aligner {
    model: Model,
}

impl Aligner {
    /// Loads an ONNX file, or a compiled Core ML model on Apple systems.
    pub fn load(model: &Path) -> Result<Self, Error> {
        Ok(Self { model: Model::load(model, &ModelOptions::default())? })
    }

    /// `progress` gets the seconds of the recording heard so far, about once for ten of them.
    pub fn align(
        &mut self,
        recording: &Path,
        text: &str,
        mut progress: impl FnMut(f64) -> Flow,
    ) -> Result<Vec<WordInRecording>, Error> {
        let mut blocks = FileAudio::open(recording)?;
        let (mut samples, mut told, mut stopped) = (0, 0, false);
        let heard = self.model.emissions(std::iter::from_fn(|| {
            let block = blocks.next()?;
            samples += block.as_ref().map_or(0, Vec::len);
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
            })
            .collect())
    }
}
