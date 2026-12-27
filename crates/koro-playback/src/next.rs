//! Which entry follows another one.

use std::collections::HashSet;

use koro_library::{QueueItem, Uuid};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Direction {
    Forward,
    Backward,
}

/// The entry after `current` in the order of the list. A book stops at a chapter without audio, to wait for it, and passes
/// over those outside its flow and those without text; a collection passes over what has no audio, and over what is in
/// `tried`. An entry that is not in the queue, such as one that was moved meanwhile, has none.
pub fn next<'a>(
    queue: &'a [QueueItem],
    current: Uuid,
    direction: Direction,
    in_book: bool,
    tried: &HashSet<Uuid>,
) -> Option<&'a QueueItem> {
    let index = queue.iter().position(|item| item.id == current)?;
    let fits = |item: &&QueueItem| {
        if in_book { item.is_primary && item.has_text } else { item.file.is_some() && !tried.contains(&item.id) }
    };
    match direction {
        Direction::Forward => queue[index + 1..].iter().find(fits),
        Direction::Backward => queue[..index].iter().rev().find(fits),
    }
}
