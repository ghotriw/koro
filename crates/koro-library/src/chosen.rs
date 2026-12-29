//! The recordings the user chose for entries, copied into the library and known to this device alone (docs/phase-4.md, 17). A copy is
//! there until it is aligned, another one is chosen, the choice is taken back, or its entry goes.

use std::fs;
use std::ops::Range;
use std::path::{Path, PathBuf};

use koro_book::{TextIdentity, TextProjection, Transcript};
use rusqlite::Connection;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::audio::project;
use crate::commands::entry;
use crate::error::{Error, Result};
use crate::files::{Unfinished, sync};
use crate::library::Library;
use crate::records::{ContentKind, EntryRecord};
use crate::store::{Json, Record, record};

/// How the audio is made of a recording: always AAC-LC.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct RecordingFormat {
    /// How much faster than the recording, 0.5 to 2, at the same pitch.
    pub tempo: f64,
    /// Bits a second.
    pub bit_rate: u32,
    /// Two channels stay two. Otherwise they become one.
    pub is_stereo: bool,
}

impl RecordingFormat {
    fn check(self) -> Result<Self> {
        let is_right = (0.5..=2.0).contains(&self.tempo) && (8_000..=512_000).contains(&self.bit_rate);
        if is_right { Ok(self) } else { Err(Error::InvalidNumber) }
    }
}

record! {
    ChosenRecord in "chosen_files" {
        entry_id: Uuid,
        /// Another one for each choice, also of the same file.
        id: Uuid,
        /// As the user knows it.
        name: String,
        /// The copy, in its folder.
        file: String,
        format: Json<RecordingFormat>,
    }
}

/// A recording that waits to be aligned.
#[derive(Debug, Clone, PartialEq)]
pub struct ChosenFile {
    pub name: String,
    pub format: RecordingFormat,
}

/// Bound to its entry, which takes it along when it is deleted.
const TABLE: &str = "CREATE TABLE IF NOT EXISTS chosen_files (
    entry_id BLOB PRIMARY KEY REFERENCES entries (id) ON DELETE CASCADE,
    id BLOB NOT NULL,
    name TEXT NOT NULL,
    file TEXT NOT NULL,
    format TEXT NOT NULL
) STRICT";

pub fn prepare(store: &Connection) -> Result<()> {
    Ok(store.execute_batch(TABLE)?)
}

/// What a recording is to say, for the aligner.
#[derive(Debug, Clone, PartialEq)]
pub struct Script {
    pub identity: TextIdentity,
    /// Of the source it was read from: other directives are another script of the same text.
    pub source_hash: String,
    /// The text of the entry, with spaces in the place of what is not spoken: every word is where it is in the text.
    pub text: String,
    /// Seconds of the recording's start to leave out.
    pub skip: f64,
    /// What to pass over, in seconds after that, at the recording's own speed.
    pub ignored: Vec<Range<f64>>,
}

impl EntryRecord {
    /// An error when the directives of the text make no sense.
    pub fn script(&self, store: &Connection) -> Result<Script> {
        let (identity, source_hash) = (self.text.0.clone(), self.source_hash.clone());
        let source = self.source(store)?;
        let is_same = |text: &TextProjection| if text.identity() == identity { Ok(()) } else { Err(Error::OtherText) };
        if self.kind == ContentKind::Document {
            let text = project(self.kind, &source)?;
            is_same(&text)?;
            return Ok(Script { identity, source_hash, text: text.text().into(), skip: 0.0, ignored: vec![] });
        }
        let read = Transcript::parse(std::str::from_utf8(&source).map_err(|_| Error::DamagedText)?)?;
        let text = read.document.projection();
        is_same(&text)?;
        let unspoken = read.unspoken.iter().map(|range| range.location..range.end()).collect::<Vec<_>>();
        Ok(Script {
            identity,
            source_hash,
            text: without(text.text(), &unspoken),
            skip: read.skip_seconds,
            ignored: read.ignore_ranges.iter().map(|range| range.start..range.end).collect(),
        })
    }
}

/// A space for every UTF-16 unit of these ranges, which are in order.
fn without(text: &str, ranges: &[Range<u32>]) -> String {
    let (mut result, mut offset) = (String::with_capacity(text.len()), 0);
    let mut ranges = ranges.iter().peekable();
    for character in text.chars() {
        let length = character.len_utf16() as u32;
        while ranges.next_if(|range| range.end <= offset).is_some() {}
        if ranges.peek().is_some_and(|range| range.contains(&offset)) {
            (0..length).for_each(|_| result.push(' '));
        } else {
            result.push(character);
        }
        offset += length;
    }
    result
}

impl Library {
    /// Copies the recording into the library for this entry, in place of one that was chosen before. A job of the entry goes: it was for
    /// something else. Nothing is aligned yet. `name` is what the user knows the file by, and `free` the space on the device.
    pub fn choose_file(
        &self,
        id: Uuid,
        file: &Path,
        name: &str,
        format: RecordingFormat,
        free: Option<u64>,
    ) -> Result<()> {
        let format = Json(format.check()?);
        self.read(|store| store.entry(id).map(drop))?;
        let needed = fs::metadata(file)?.len().saturating_mul(3) / 2;
        if free.is_some_and(|free| free < needed) {
            return Err(Error::NoSpace { needed });
        }
        // Before the change, which holds up every other.
        let chosen = Uuid::new_v4();
        let extension = Path::new(name).extension().and_then(|extension| extension.to_str());
        let extension = extension.filter(|extension| extension.chars().all(|it| it.is_ascii_alphanumeric()));
        let copy = format!("{chosen}.{}", extension.unwrap_or("audio").to_lowercase());
        let place = self.files.chosen.join(&copy);
        let mut unfinished = Unfinished::default();
        unfinished.add(place.clone());
        // Never a second name for the user's file, which can change.
        fs::copy(file, &place)?;
        sync(&place)?;
        self.change(|change| {
            change.added.take(unfinished);
            entry(change, id)?;
            change.execute("DELETE FROM jobs WHERE entry_id = ?", [id])?;
            ChosenRecord { entry_id: id, id: chosen, name: name.into(), file: copy, format }.save(change)
        })
    }

    /// "Use the Book's Voice": the chosen file goes, with the job that was to align it. The audio of the entry stays.
    pub fn forget_file(&self, entry: Uuid) -> Result<()> {
        self.change(|change| {
            if change.execute("DELETE FROM chosen_files WHERE entry_id = ?", [entry])? > 0 {
                change.execute("DELETE FROM jobs WHERE entry_id = ?", [entry])?;
            }
            Ok(())
        })
    }

    /// Where the copy of a chosen file is.
    pub fn chosen_file(&self, recording: &crate::jobs::Recording) -> PathBuf {
        self.files.chosen.join(&recording.file)
    }

    /// What the recording of the entry is to say; none when the entry was deleted.
    pub fn script(&self, id: Uuid) -> Result<Option<Script>> {
        self.read(|store| EntryRecord::find(store, id)?.map(|entry| entry.script(store)).transpose())
    }
}
