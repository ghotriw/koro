//! Whether a recording says the text it was aligned with. Each word gets the best place there is, also in a recording of something else, so the
//! share of the words that are found tells little. How the numbers were found is in docs/phase-4.md, 22.

use koro_speech::WordInRecording;

/// Some stretch of the text is surely in the recording: a part of it is enough, since a recording can stop early.
pub(crate) fn fits(words: &[WordInRecording]) -> bool {
    // A word that cannot be read is no sign of anything, but it takes its time.
    let words: Vec<_> =
        words.iter().enumerate().filter_map(|(at, word)| Some((at, word, f64::from(word.score?)))).collect();
    let count = (words.len() / 5).clamp(10, 50).min(words.len());
    count > 0
        && words.windows(count).any(|stretch| {
            let mut spoken = stretch.iter().filter(|(_, word, _)| word.spoken).map(|(_, word, _)| &word.word);
            let Some(first) = spoken.next() else { return false };
            let length = spoken.next_back().unwrap_or(first).end - first.start;
            let score: f64 = stretch.iter().filter(|(_, word, _)| word.spoken).map(|(.., score)| score).sum();
            // A short text can be found word by word all over a long recording.
            score >= 0.5 * count as f64 && length <= (stretch[count - 1].0 - stretch[0].0 + 1) as f64
        })
}

#[cfg(test)]
mod tests {
    use koro_speech::TimedWord;

    use super::*;

    /// A score for each word; one below zero is not spoken. A word is said every `pace` seconds.
    fn words(scores: &[f32], pace: f64) -> Vec<WordInRecording> {
        let word = |(index, &score): (usize, &f32)| {
            let (start, offset) = (index as f64 * pace, index as u32 * 5);
            let word = TimedWord { start_offset: offset, end_offset: offset + 4, start, end: start + 0.2 };
            WordInRecording { word, spoken: score >= 0.0, score: Some(score.max(0.0)) }
        };
        scores.iter().enumerate().map(word).collect()
    }

    fn part(count: usize, of: usize, score: f32) -> Vec<f32> {
        (0..of).map(|index| if index < count { score } else { -1.0 }).collect()
    }

    #[test]
    fn a_part_of_the_text_that_is_surely_there_is_enough() {
        assert!(fits(&words(&[0.9; 300], 0.4)));
        assert!(fits(&words(&part(250, 1000, 0.95), 0.4)));
        assert!(fits(&words(&part(50, 5000, 0.95), 0.4)));
        assert!(!fits(&words(&part(20, 5000, 0.95), 0.4)));
        assert!(!fits(&words(&[0.4; 300], 0.4)));
        assert!(!fits(&words(&part(0, 300, 0.0), 0.4)));
    }

    #[test]
    fn a_short_text_needs_more_of_itself() {
        assert!(fits(&words(&part(5, 9, 0.95), 0.4)));
        assert!(!fits(&words(&part(3, 9, 0.95), 0.4)));
        assert!(fits(&words(&part(10, 20, 0.9), 0.4)));
        assert!(!fits(&words(&part(4, 20, 0.95), 0.4)));
        assert!(fits(&words(&[0.9], 0.4)));
        assert!(!fits(&[]));
    }

    #[test]
    fn words_spread_over_the_recording_are_no_text() {
        assert!(!fits(&words(&[1.0; 20], 3.0)));
        assert!(fits(&words(&[1.0; 20], 0.9)));
    }

    #[test]
    fn words_that_cannot_be_read_do_not_count() {
        let mut all = words(&[0.9; 60], 0.4);
        all.iter_mut().filter(|word| word.word.start_offset % 3 > 0).for_each(|word| word.score = None);
        assert!(fits(&all));
        all.iter_mut().for_each(|word| word.score = None);
        assert!(!fits(&all));
    }
}
