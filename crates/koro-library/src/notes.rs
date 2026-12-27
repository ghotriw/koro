//! Finds the quotes of notes again after the text around them changed.

use koro_book::{TextEdit, TextProjection, Utf16Range};
use rusqlite::Connection;
use uuid::Uuid;

use crate::error::Result;
use crate::records::{NoteRecord, Span};
use crate::store::{Json, Record};

impl From<Utf16Range> for Span {
    fn from(range: Utf16Range) -> Self {
        Self { location: range.location, length: range.length }
    }
}

impl From<Span> for Utf16Range {
    fn from(span: Span) -> Self {
        Self::new(span.location, span.length)
    }
}

/// Finds the notes of the entry that were made in another text in `text`. One whose quote is not found keeps its quote
/// and comment, without a place. `edit` made this text, when it is known.
///
/// No version moves: a place follows from the text, and a version raised for it would win over a comment edited on
/// another device.
pub fn reanchor(store: &Connection, entry: Uuid, text: &TextProjection, edit: Option<&TextEdit>) -> Result<()> {
    let identity = text.identity();
    for mut note in NoteRecord::select(store, "WHERE entry_id = ?", [entry])? {
        // Made in this very text: the range is exact.
        if *note.text == identity && note.range.is_some() {
            continue;
        }
        let found = locate(&note, text.text(), edit);
        if found.is_some() {
            note.text = Json(identity.clone());
        }
        note.range = found.map(Json);
        note.save(store)?;
    }
    Ok(())
}

/// A note made in the text before the edit moves with it, and its quote must be there: a "the" elsewhere is not taken for
/// it. Otherwise the quote must still be at its old place. Failing that its only occurrence is taken. A quote that occurs
/// more than once cannot be told from its twins, so it is not guessed.
fn locate(note: &NoteRecord, text: &str, edit: Option<&TextEdit>) -> Option<Span> {
    let quote = note.quote.as_str();
    if quote.is_empty() {
        return None;
    }
    if let Some(Json(old)) = note.range {
        let expected = match edit.filter(|edit| edit.from == *note.text) {
            Some(edit) => edit.map(old.into()).map(Span::from),
            None => Some(old),
        };
        if let Some(expected) = expected
            && byte_offset(text, expected.location).is_some_and(|start| text[start..].starts_with(quote))
        {
            return Some(expected);
        }
    }
    let first = text.find(quote)?;
    let next = first + text[first..].chars().next().map_or(1, char::len_utf8);
    if text[next..].contains(quote) {
        return None;
    }
    let units = |text: &str| text.encode_utf16().count() as u32;
    Some(Span { location: units(&text[..first]), length: units(quote) })
}

/// Where the UTF-16 offset is in the text; none outside it and inside a character.
fn byte_offset(text: &str, offset: u32) -> Option<usize> {
    let mut units = 0;
    let ends = std::iter::once(0).chain(text.char_indices().map(|(at, character)| at + character.len_utf8()));
    let mut widths = text.chars().map(|character| character.len_utf16() as u32);
    for end in ends {
        if units == offset {
            return Some(end);
        }
        units += widths.next()?;
    }
    None
}

/// The offset, or the start of the character it is inside of. Beyond the text it is the end.
pub fn floor_offset(text: &str, offset: u32) -> u32 {
    let mut units = 0;
    for character in text.chars() {
        let next = units + character.len_utf16() as u32;
        if next > offset {
            return units;
        }
        units = next;
    }
    units
}

/// The text of a range; none when it is not in the text whole.
pub fn slice(text: &str, range: Span) -> Option<&str> {
    let start = byte_offset(text, range.location)?;
    let end = start + byte_offset(&text[start..], range.length)?;
    Some(&text[start..end])
}
