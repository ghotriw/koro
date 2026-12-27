//! Which entry follows another one.

use std::collections::HashSet;

use super::*;
use crate::next::next;

/// From "a" for audio, "s" for silent, "x" for an auxiliary chapter with audio, "y" without, "p" for a picture.
fn queue(kinds: &str) -> Vec<QueueItem> {
    let item = |(index, kind)| QueueItem {
        id: Uuid::from_u128(index as u128),
        is_primary: !matches!(kind, 'x' | 'y'),
        has_text: kind != 'p',
        file: matches!(kind, 'a' | 'x').then(PathBuf::new),
    };
    kinds.chars().enumerate().map(item).collect()
}

/// The places after and before the one at `from`, each to its next one.
fn way(kinds: &str, from: u128, in_book: bool) -> (Option<u128>, Option<u128>) {
    let queue = queue(kinds);
    let next = |direction| {
        next(&queue, Uuid::from_u128(from), direction, in_book, &HashSet::new()).map(|item| item.id.as_u128())
    };
    (next(Direction::Backward), next(Direction::Forward))
}

#[test]
fn a_collection_passes_over_entries_without_audio() {
    assert_eq!(way("assa", 0, false), (None, Some(3)));
    assert_eq!(way("assa", 3, false), (Some(0), None));
    // It knows no chapters outside a flow.
    assert_eq!(way("ax", 0, false), (None, Some(1)));
    assert_eq!(way("as", 0, false), (None, None));
}

#[test]
fn a_book_waits_for_a_chapter_without_audio_and_passes_over_those_outside_the_flow_and_without_text() {
    assert_eq!(way("asa", 0, true), (None, Some(1)));
    assert_eq!(way("asa", 2, true), (Some(1), None));
    assert_eq!(way("axya", 0, true), (None, Some(3)));
    assert_eq!(way("axya", 3, true), (Some(0), None));
    assert_eq!(way("papsp", 1, true), (None, Some(3)));
    assert_eq!(way("papsp", 3, true), (Some(1), None));
    assert_eq!(way("axx", 0, true), (None, None));
    // From an auxiliary chapter that the user chose it goes on in the flow.
    assert_eq!(way("axa", 1, true), (Some(0), Some(2)));
}

#[test]
fn an_entry_that_is_not_in_the_folder_has_no_next_one() {
    assert_eq!(way("aa", 9, false), (None, None));
    let queue = queue("aaa");
    let tried = HashSet::from([queue[1].id]);
    assert_eq!(next(&queue, queue[0].id, Direction::Forward, false, &tried).unwrap().id, queue[2].id);
}
