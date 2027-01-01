//! The audio of an entry: the only place that replaces or removes it, whatever the source. Audio always has word timings
//! of the entry's text, so that every place in the text has its second.

use std::fs;
use std::path::PathBuf;

use koro_book::{TextEdit, TextIdentity, TextProjection, TimedWord, sha256_hex, text_document};
use rusqlite::Connection;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::change::Change;
use crate::error::{Error, Result};
use crate::files::Unfinished;
use crate::jobs::{JobRecord, can_remove_audio};
use crate::library::Library;
use crate::notes;
use crate::position::Position;
use crate::records::{ContentKind, EntryRecord, FolderKind, FolderRecord};
use crate::store::{Json, Record, value};
use crate::timings;

/// What the audio was made with.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AudioOrigin {
    /// It can be made again.
    Generated { voice: String, speed: f64, model_version: String },
    /// A recording of the user's, which may exist in one copy only. The name is for display.
    UserFile { name: String },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Audio {
    /// SHA-256 of the file, which may be on another device.
    pub hash: String,
    pub size: u64,
    pub origin: AudioOrigin,
    /// The text the timings were made for, and their hash.
    pub text: TextIdentity,
    pub timings_hash: String,
}

/// Audio that the user agreed to lose: what they were asked about, and no other one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgreedAudio {
    pub entry: Uuid,
    pub hash: String,
    /// They were told that it is a recording, or that it was generated.
    pub is_recording: bool,
}

/// Audio that was made for an entry.
pub struct NewAudio {
    /// It is moved into the library, under a name of its own. When that fails it stays where it is.
    pub file: PathBuf,
    pub origin: AudioOrigin,
    /// The text it was made for.
    pub text: TextIdentity,
    pub words: Vec<TimedWord>,
}

/// The text of an entry as its source gives it.
pub fn project(kind: ContentKind, source: &[u8]) -> Result<TextProjection> {
    Ok(document(kind, source)?.projection())
}

pub fn document(kind: ContentKind, source: &[u8]) -> Result<koro_book::ChapterDocument> {
    match kind {
        ContentKind::Markdown => Ok(text_document(std::str::from_utf8(source).map_err(|_| Error::DamagedText)?)),
        ContentKind::Document => Ok(koro_book::ChapterDocument::from_json(source)?),
    }
}

impl EntryRecord {
    /// The source of the text, checked against its hash.
    pub fn source(&self, store: &Connection) -> Result<Vec<u8>> {
        self.checked(self.unchecked_source(store)?)
    }

    /// For a reader of many texts, which checks them elsewhere.
    pub fn unchecked_source(&self, store: &Connection) -> Result<Vec<u8>> {
        value(store, "SELECT source FROM texts WHERE entry_id = ?", self.id)?.ok_or(Error::MissingText)
    }

    fn checked(&self, source: Vec<u8>) -> Result<Vec<u8>> {
        if self.is_source(&source) { Ok(source) } else { Err(Error::DamagedText) }
    }

    pub fn is_source(&self, source: &[u8]) -> bool {
        sha256_hex(source) == self.source_hash
    }

    pub fn projection(&self, store: &Connection) -> Result<TextProjection> {
        project(self.kind, &self.source(store)?)
    }

    /// The timings of the audio, when they are of the text the entry has.
    pub fn words(&self, store: &Connection) -> Result<Vec<TimedWord>> {
        if self.audio.as_ref().is_none_or(|audio| audio.text != *self.text) {
            return Ok(vec![]);
        }
        self.stored_words(store)
    }

    /// The timings, whatever text they are of.
    pub fn stored_words(&self, store: &Connection) -> Result<Vec<TimedWord>> {
        let json: Option<Vec<u8>> = value(store, "SELECT words FROM timings WHERE entry_id = ?", self.id)?;
        json.map_or(Ok(vec![]), |json| timings::decode(&json))
    }

    /// The audio came from a file of the user's: an edit does not drop it, and it may be the only copy.
    pub fn has_recording(&self) -> bool {
        self.audio.as_ref().is_some_and(|audio| matches!(audio.origin, AudioOrigin::UserFile { .. }))
    }

    /// The position, without a place that was made in another text.
    pub fn position(&self) -> Position {
        let place = self.place.as_ref().map(|place| place.0.clone()).filter(|place| place.text == *self.text);
        Position { place, listened: self.listened.as_ref().map(|listened| listened.0.clone()) }
    }

    pub fn set_position(&mut self, position: Position) {
        self.place = position.place.map(Json);
        self.listened = position.listened.map(Json);
    }

    /// Brings the place in the text up to the seconds. Only while the audio, the timings and the text belong together:
    /// before the audio is replaced, and once there are new timings.
    pub fn keep_place(&mut self, store: &Connection, timings_changed: bool) -> Result<()> {
        let mut position = self.position();
        let Some(audio) = self.audio.as_ref().filter(|audio| position.seconds_in(&audio.hash).is_some()) else {
            return Ok(());
        };
        position.derive_place(&audio.hash, timings_changed, &self.words(store)?, &self.projection(store)?);
        self.set_position(position);
        Ok(())
    }

    pub fn set_words(&mut self, store: &Connection, words: &[TimedWord]) -> Result<String> {
        let json = timings::encode(words);
        self.store_words(store, &json)?;
        Ok(sha256_hex(&json))
    }

    /// Stores timings as they came, so that they keep their hash.
    pub fn store_words(&self, store: &Connection, json: &[u8]) -> Result<()> {
        store
            .prepare_cached("INSERT OR REPLACE INTO timings (entry_id, words) VALUES (?, ?)")?
            .execute((self.id, json))?;
        Ok(())
    }

    /// Removes the audio. The seconds were measured in it, so they go too; the place in the text stays.
    pub fn remove_audio(&mut self, change: &mut Change) -> Result<()> {
        if self.audio.is_none() {
            return Ok(());
        }
        self.keep_place(change, false)?;
        self.discard_file(change);
        change.forget_audio_in_job(self)?;
        self.audio = None;
        self.listened = None;
        change.execute("DELETE FROM timings WHERE entry_id = ?", [self.id])?;
        Ok(())
    }

    /// The store names the file no more.
    pub fn discard_file(&mut self, change: &mut Change) {
        if let Some(name) = self.audio_file.take() {
            change.replaced.add(change.files.audio.join(name));
        }
    }

    /// Changes the text of a Markdown entry with its audio, its place and its notes.
    ///
    /// Generated audio speaks the old text and can be made again, so it goes. A recording stays, with the timings of the
    /// words that are still there; if none are, the edit fails unless the user agreed to delete it. A change that keeps
    /// the text, such as one word made bold, keeps everything.
    pub fn change_text(&mut self, change: &mut Change, body: &str, agreed: Option<&str>) -> Result<Option<TextEdit>> {
        let old = self.projection(change)?;
        let new = project(self.kind, body.as_bytes())?;
        let mut edit = None;
        if old.identity() != new.identity() {
            if self.has_recording() {
                let words = timings::carried(&self.words(change)?, &old, &new);
                if !words.is_empty() {
                    self.keep_place(change, false)?;
                    let timings_hash = self.set_words(change, &words)?;
                    let audio = self.audio.as_mut().expect("a recording is audio");
                    audio.text = new.identity();
                    audio.timings_hash = timings_hash;
                } else {
                    let recording = self.audio.as_ref().expect("a recording is audio").hash.clone();
                    if agreed != Some(recording.as_str()) {
                        return Err(Error::RecordingWouldBeLost { recording });
                    }
                    self.remove_audio(change)?;
                    self.deleted_recordings.push(recording);
                }
            } else {
                self.remove_audio(change)?;
            }
            let change = TextEdit::between(&old, &new);
            self.move_place(&change, &new);
            edit = Some(change);
        }
        self.set_source(change, body.as_bytes(), &new)?;
        notes::reanchor(change, self.id, &new, edit.as_slice())?;
        Ok(edit)
    }

    /// The place moves with the text around it, and keeps its date: an edit is no reading.
    pub fn move_place(&mut self, edit: &TextEdit, new: &TextProjection) {
        self.place = self.position().place.and_then(|place| place.moved(edit, new)).map(Json);
    }

    /// Stores the source of the text, and what is known of the text without reading it.
    pub fn set_source(&mut self, store: &Connection, source: &[u8], text: &TextProjection) -> Result<()> {
        self.source_hash = sha256_hex(source);
        self.text = Json(text.identity());
        self.text_length = text.length();
        // The entry first: its text belongs to it.
        self.save(store)?;
        store
            .prepare_cached("INSERT OR REPLACE INTO texts (entry_id, source) VALUES (?, ?)")?
            .execute((self.id, source))?;
        Ok(())
    }
}

/// Audio whose file is in the library's folder, but not named by the store yet.
pub(crate) struct BroughtIn {
    new: NewAudio,
    hash: String,
    size: u64,
    name: String,
    unfinished: Unfinished,
}

impl Library {
    /// Gives the entry new audio, in place of what it had. The place of the user stays at the same word.
    pub fn install_audio(&self, entry: Uuid, new: NewAudio) -> Result<()> {
        let new = self.bring_in(new)?;
        self.change(|change| change.install(entry, new))
    }

    /// Before the change, which holds up every other: a long file takes a while.
    pub(crate) fn bring_in(&self, new: NewAudio) -> Result<BroughtIn> {
        let mut file = fs::File::open(&new.file)?;
        let hash = koro_book::hash_of_file(&mut file)?;
        let size = file.metadata()?.len();
        drop(file);
        if let AudioOrigin::Generated { speed, .. } = new.origin
            && !(speed.is_finite() && speed > 0.0)
        {
            return Err(Error::InvalidNumber);
        }
        // A name of its own: the store names the old file until the change is stored. The file given stays until then too, as
        // it can be the only copy.
        let extension = new.file.extension().and_then(|extension| extension.to_str()).unwrap_or("m4a");
        let name = format!("{}.{extension}", Uuid::new_v4());
        let destination = self.files.audio.join(&name);
        let mut unfinished = Unfinished::default();
        unfinished.add(destination.clone());
        // A second name for the same file where the system allows it, which takes no time and no space.
        if fs::hard_link(&new.file, &destination).is_err() {
            fs::copy(&new.file, &destination)?;
        }
        crate::files::sync(&destination)?;
        Ok(BroughtIn { new, hash, size, name, unfinished })
    }

    /// Removes this audio and says of how many entries: to the user each is then as one that never had any. Audio that came
    /// meanwhile stays, and so does audio that is about to be replaced, and that of `playing`.
    ///
    /// It goes from all devices, generated or a recording, like everything else that the user deletes.
    pub fn remove_audio(&self, agreed: &[AgreedAudio], playing: Option<Uuid>) -> Result<u32> {
        self.change(|change| {
            let mut count = 0;
            for AgreedAudio { entry, hash, is_recording } in agreed.iter().filter(|it| Some(it.entry) != playing) {
                // One can have been deleted while they were on the screen.
                let Some(mut record) = EntryRecord::find(change, *entry)? else { continue };
                // A recording can have the bytes of the speech.
                let is_same = record.audio.as_ref().is_some_and(|audio| audio.hash == *hash);
                if !is_same || record.has_recording() != *is_recording {
                    continue;
                }
                if !can_remove_audio(&record, JobRecord::find(change, *entry)?.as_ref()) {
                    continue;
                }
                record.remove_audio(change)?;
                if *is_recording {
                    record.deleted_recordings.push(hash.clone());
                }
                record.mark_updated(change.now);
                record.save(change)?;
                count += 1;
            }
            Ok(count)
        })
    }
}

impl Change<'_> {
    pub(crate) fn install(&mut self, entry: Uuid, brought: BroughtIn) -> Result<()> {
        let BroughtIn { new, hash, size, name, unfinished } = brought;
        self.added.take(unfinished);
        let mut record = EntryRecord::find(self, entry)?.ok_or(Error::EntryDeleted)?;
        if new.text != *record.text {
            return Err(Error::OtherText);
        }
        timings::require_usable(&new.words, record.text_length)?;
        record.keep_place(self, false)?;

        let previous = record.audio.as_ref().map(|audio| audio.hash.clone());
        let is_same = previous.as_ref() == Some(&hash);
        if !is_same && record.has_recording() {
            record.deleted_recordings.extend(previous);
        }
        record.discard_file(self);
        self.replaced.add(new.file);
        let timings_hash = record.set_words(self, &new.words)?;
        record.audio = Some(Json(Audio { hash: hash.clone(), size, origin: new.origin, text: new.text, timings_hash }));
        record.audio_file = Some(name);

        let mut position = record.position();
        position.settle(&hash, is_in_book(self, &record)?, &new.words, record.text_length);
        record.set_position(position);
        record.keep_place(self, is_same)?;
        record.mark_updated(self.now);
        record.save(self)
    }
}

pub fn is_in_book(store: &Connection, entry: &EntryRecord) -> Result<bool> {
    Ok(FolderRecord::find(store, entry.folder_id)?.is_some_and(|folder| folder.kind == FolderKind::Book))
}
