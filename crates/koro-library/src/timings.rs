//! When each word of a text is spoken.

use std::collections::HashMap;
use std::ops::Range;

use koro_book::TextProjection;
use serde::{Deserialize, Serialize};

use crate::error::{Error, Result};

/// A word of the text and when it is spoken. Offsets in UTF-16, times in seconds.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(from = "(u32, u32, f64, f64)", into = "(u32, u32, f64, f64)")]
pub struct WordTiming {
    pub start_offset: u32,
    pub end_offset: u32,
    pub start: f64,
    pub end: f64,
}

impl From<(u32, u32, f64, f64)> for WordTiming {
    fn from((start_offset, end_offset, start, end): (u32, u32, f64, f64)) -> Self {
        Self { start_offset, end_offset, start, end }
    }
}

impl From<WordTiming> for (u32, u32, f64, f64) {
    fn from(word: WordTiming) -> Self {
        (word.start_offset, word.end_offset, word.start, word.end)
    }
}

pub fn encode(words: &[WordTiming]) -> Vec<u8> {
    serde_json::to_vec(words).expect("numbers are always JSON")
}

pub fn decode(json: &[u8]) -> Result<Vec<WordTiming>> {
    serde_json::from_slice(json).map_err(|_| Error::UnusableTimings)
}

/// Refuses timings that place no word in a text of `length`, or one outside it. Audio always has timings of its text, so
/// that every place in the text has its second.
pub fn require_usable(words: &[WordTiming], length: u32) -> Result<()> {
    let fits = |word: &WordTiming| {
        word.start_offset < word.end_offset
            && word.end_offset <= length
            && word.start >= 0.0
            && word.end >= word.start
            && word.end.is_finite()
    };
    if words.is_empty() || !words.iter().all(fits) { Err(Error::UnusableTimings) } else { Ok(()) }
}

/// The timings of the words of `old` that `new` still has.
pub fn carried(words: &[WordTiming], old: &TextProjection, new: &TextProjection) -> Vec<WordTiming> {
    let before: Vec<u16> = old.text().encode_utf16().collect();
    let after: Vec<u16> = new.text().encode_utf16().collect();
    let limit = before.len().min(after.len());
    let mut prefix = before.iter().zip(&after).take_while(|(a, b)| a == b).count();
    // Deleting "two" of "two three" leaves a "t" both have. The end may then match the whole word that is left.
    if let Some(partial) = words.iter().find(|word| (word.start_offset..word.end_offset).contains(&(prefix as u32))) {
        prefix = partial.start_offset as usize;
    }
    let suffix = before.iter().rev().zip(after.iter().rev()).take(limit - prefix).take_while(|(a, b)| a == b).count();

    let (old_end, new_end) = (before.len() - suffix, after.len() - suffix);
    let spans = matching_spans(&before, prefix..old_end, &after, prefix..new_end);
    let mapped = |index: usize| -> Option<usize> {
        if index < prefix {
            return Some(index);
        }
        if index >= old_end {
            return Some(index - old_end + new_end);
        }
        let span = &spans[spans.partition_point(|span| span.old.end <= index)..].first()?;
        span.old.contains(&index).then(|| index - span.old.start + span.new_start)
    };
    let moved = |word: &WordTiming| {
        let (start, end) = (word.start_offset as usize, word.end_offset as usize);
        if start >= end || end > before.len() {
            return None;
        }
        let new_start = mapped(start)?;
        let new_end = new_start + end - start;
        // The whole word, and in one piece.
        (mapped(end - 1)? + 1 == new_end && before[start..end] == after[new_start..new_end]).then_some(WordTiming {
            start_offset: new_start as u32,
            end_offset: new_end as u32,
            ..*word
        })
    };
    words.iter().filter_map(moved).collect()
}

/// A part of the old text that is in the new one.
#[derive(Clone)]
struct Match {
    old: Range<usize>,
    new_start: usize,
}

/// Myers' diff, bounded by the number of changes and not by the length of what stayed. Each diagonal keeps the furthest
/// place in the old text and the matches on the way there.
fn matching_spans(before: &[u16], old: Range<usize>, after: &[u16], new: Range<usize>) -> Vec<Match> {
    const BUDGET: isize = 256;
    if old.is_empty() || new.is_empty() {
        return vec![];
    }
    if old.len().abs_diff(new.len()) > BUDGET as usize {
        return matching_passages(before, old, after, new);
    }
    // Both ranges start at one offset, so diagonal 0 begins there.
    let mut paths: HashMap<isize, (usize, Vec<Match>)> = HashMap::new();
    for distance in 0..=BUDGET {
        let mut next = HashMap::new();
        for diagonal in (-distance..=distance).step_by(2) {
            let deletion = paths.get(&(diagonal - 1));
            let insertion = paths.get(&(diagonal + 1));
            let (start, mut spans) = match (deletion, insertion) {
                _ if distance == 0 => (old.start, vec![]),
                (Some(deletion), insertion) if insertion.is_none_or(|insertion| deletion.0 >= insertion.0) => {
                    (deletion.0 + 1, deletion.1.clone())
                }
                (_, Some(insertion)) => insertion.clone(),
                _ => continue,
            };
            let new_start = start as isize - diagonal;
            if start > old.end || new_start > new.end as isize {
                continue;
            }
            let new_start = new_start as usize;
            let same = before[start..old.end].iter().zip(&after[new_start..new.end]).take_while(|(a, b)| a == b);
            let end = start + same.count();
            if start < end {
                spans.push(Match { old: start..end, new_start });
            }
            if end == old.end && new_start + end - start == new.end {
                return spans;
            }
            next.insert(diagonal, (end, spans));
        }
        paths = next;
    }
    matching_passages(before, old, after, new)
}

/// For large edits: blocks of the old text are looked for at every offset of the new one, and each find grows in both
/// directions. No text is used twice.
fn matching_passages(before: &[u16], old: Range<usize>, after: &[u16], new: Range<usize>) -> Vec<Match> {
    const WIDTH: usize = 16;
    let mut blocks: HashMap<&[u16], Vec<usize>> = HashMap::new();
    // From the end, so that of repeated blocks the first is taken first.
    for index in (0..old.len() / WIDTH).rev() {
        let start = old.start + index * WIDTH;
        blocks.entry(&before[start..start + WIDTH]).or_default().push(start);
    }
    let mut spans = vec![];
    let (mut old_floor, mut new_floor) = (old.start, new.start);
    let mut cursor = new.start;
    while cursor + WIDTH <= new.end && old_floor + WIDTH <= old.end {
        let found = blocks.get_mut(&after[cursor..cursor + WIDTH]).and_then(|starts| {
            while starts.last().is_some_and(|&start| start < old_floor) {
                starts.pop();
            }
            starts.last().copied()
        });
        let Some(anchor) = found else {
            cursor += 1;
            continue;
        };
        let back = before[old_floor..anchor].iter().rev().zip(after[new_floor..cursor].iter().rev());
        let back = back.take_while(|(a, b)| a == b).count();
        let ahead = before[anchor..old.end].iter().zip(&after[cursor..new.end]).take_while(|(a, b)| a == b).count();
        spans.push(Match { old: anchor - back..anchor + ahead, new_start: cursor - back });
        old_floor = anchor + ahead;
        new_floor = cursor + ahead;
        cursor = new_floor;
    }
    spans
}
