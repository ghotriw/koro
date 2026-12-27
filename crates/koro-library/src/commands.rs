//! What the user changes in folders, entries and notes. Deletions are in `delete`, audio is in `audio`.

use std::collections::HashMap;
use std::fs;
use std::path::Path;
use std::sync::PoisonError;

use koro_book::{TextEdit, TextIdentity, decode_text, header_title, sha256_hex};
use rusqlite::Connection;
use uuid::Uuid;

use crate::audio::{AudioSource, is_in_book, project};
use crate::change::Change;
use crate::error::{Error, Result};
use crate::hierarchy::Hierarchy;
use crate::library::Library;
use crate::notes::{floor_offset, slice};
use crate::position::Place;
use crate::records::*;
use crate::store::{Json, Record};
use crate::time::{Dated, Time};

/// What the user sets in a folder's properties.
#[derive(Debug, Clone)]
pub struct FolderProperties {
    pub name: String,
    pub icon: String,
    pub continuous_playback: bool,
}

/// A change of a text in an editor. `from` is what the user started from: another window or device can have changed it
/// since, and then the change is `ChangedMeanwhile`.
#[derive(Debug, Clone)]
pub struct TextChange {
    pub from: String,
    pub to: String,
}

impl TextChange {
    fn check(&self, current: &str) -> Result<()> {
        if current == self.from || current == self.to { Ok(()) } else { Err(Error::ChangedMeanwhile) }
    }
}

/// What becomes of a folder's cover.
#[derive(Debug, Clone)]
pub enum CoverChange {
    Remove,
    /// A JPEG.
    Set(Vec<u8>),
}

/// A quote the user chose on the screen.
#[derive(Debug, Clone)]
pub struct NewNote {
    pub entry: Uuid,
    /// The text on the screen, and the range in it.
    pub text: TextIdentity,
    pub start_offset: u32,
    pub end_offset: u32,
    pub comment: String,
}

pub fn folder(store: &Connection, id: Uuid) -> Result<FolderRecord> {
    FolderRecord::find(store, id)?.ok_or(Error::FolderDeleted)
}

pub fn entry(store: &Connection, id: Uuid) -> Result<EntryRecord> {
    EntryRecord::find(store, id)?.ok_or(Error::EntryDeleted)
}

fn note(store: &Connection, id: Uuid) -> Result<NoteRecord> {
    NoteRecord::find(store, id)?.ok_or(Error::NoteDeleted)
}

/// The entries of a folder, in the order of every list and of playback.
pub fn entries_of(store: &Connection, folder: Uuid) -> Result<Vec<EntryRecord>> {
    let mut entries = EntryRecord::select(store, "WHERE folder_id = ?", [folder])?;
    entries.sort_by_key(EntryRecord::sort_key);
    Ok(entries)
}

fn next_position(store: &Connection, folder: Uuid) -> Result<i64> {
    Ok(entries_of(store, folder)?.last().map_or(0, |entry| entry.sort_order.position + 1))
}

/// The position of a new folder: after all others.
pub fn next_folder_position(store: &Connection) -> Result<i64> {
    Ok(store.query_row("SELECT coalesce(max(sort_position) + 1, 0) FROM folders", [], |row| row.get(0))?)
}

impl Change<'_> {
    /// Stores a cover, a JPEG as the app made it, and returns its name and hash.
    pub fn add_cover(&mut self, image: &[u8]) -> Result<(String, String)> {
        let name = format!("{}.jpg", Uuid::new_v4());
        let path = self.files.covers.join(&name);
        self.added.add(path.clone());
        fs::write(&path, image)?;
        crate::files::sync(&path)?;
        Ok((name, sha256_hex(image)))
    }

    /// Gives the folder another cover, or none. Says whether it had another one.
    fn replace_cover(&mut self, folder: &mut FolderRecord, image: Option<&[u8]>) -> Result<bool> {
        let is_same = match image {
            // Both the hash and the file: one of them can be damaged, and choosing the cover again repairs it.
            Some(image) => {
                let stored = folder.cover_file.as_ref().map(|file| fs::read(self.files.covers.join(file)));
                folder.cover_hash.as_deref() == Some(&*sha256_hex(image))
                    && matches!(stored, Some(Ok(stored)) if stored == image)
            }
            None => folder.cover_file.is_none() && folder.cover_hash.is_none(),
        };
        if is_same && folder.awaited_cover_hash.is_none() {
            return Ok(false);
        }
        let (file, hash) = image.map(|image| self.add_cover(image)).transpose()?.unzip();
        if let Some(old) = std::mem::replace(&mut folder.cover_file, file) {
            self.replaced.add(self.files.covers.join(old));
        }
        folder.cover_hash = hash;
        // The user's own choice replaces a cover that is still on its way.
        folder.awaited_cover_hash = None;
        Ok(true)
    }

    pub fn save_folder(&mut self, folder: &FolderRecord) -> Result<()> {
        folder.save(self)?;
        self.changes.folders.insert(folder.id);
        Ok(())
    }

    fn save_entry(&mut self, entry: &EntryRecord) -> Result<()> {
        entry.save(self)?;
        self.changes.entries.insert(entry.id);
        Ok(())
    }

    fn note_activity(&mut self, id: Uuid) -> Result<()> {
        let mut folder = folder(self, id)?;
        folder.note_activity(self.now);
        self.save_folder(&folder)
    }
}

// Folders.
impl Library {
    /// Makes a folder in `parent`, or at the top. The cover is a JPEG.
    pub fn add_folder(&self, new: FolderProperties, cover: Option<&[u8]>, parent: Option<Uuid>) -> Result<Uuid> {
        self.change(|change| {
            if let Some(parent) = parent
                && folder(change, parent)?.kind == FolderKind::Book
            {
                return Err(Error::MoveNotPossible);
            }
            let position = next_folder_position(change)?;
            let (id, now) = (Uuid::new_v4(), change.now);
            let mut record = FolderRecord::new(id, new.name, new.icon, FolderKind::Collection, position, now);
            record.parent_id = parent;
            // The default stays undated: nobody chose it.
            record.continuous_playback.choose(new.continuous_playback, now);
            if let Some(cover) = cover {
                let (file, hash) = change.add_cover(cover)?;
                record.cover_file = Some(file);
                record.cover_hash = Some(hash);
            }
            change.save_folder(&record)?;
            Ok(id)
        })
    }

    /// Changes the properties that differ between `from`, which the user started from, and `to`. The others stay as they
    /// are now, and so does the cover without a change of it. What the folder has already is no change: a version raised for
    /// nothing would win over a change made on another device.
    pub fn change_folder(
        &self,
        id: Uuid,
        from: FolderProperties,
        to: FolderProperties,
        cover: Option<CoverChange>,
    ) -> Result<()> {
        self.change(|change| {
            let mut record = folder(change, id)?;
            let mut is_updated = false;
            if to.name != from.name && to.name != record.name {
                record.name = to.name;
                is_updated = true;
            }
            if to.icon != from.icon && to.icon != record.icon {
                record.icon = to.icon;
                is_updated = true;
            }
            is_updated |= match cover {
                Some(CoverChange::Set(image)) => change.replace_cover(&mut record, Some(&image))?,
                Some(CoverChange::Remove) => change.replace_cover(&mut record, None)?,
                None => false,
            };
            // It has a date of its own, so it raises no version.
            let is_other_playback = to.continuous_playback != from.continuous_playback
                && to.continuous_playback != record.continuous_playback.value;
            if is_other_playback {
                record.continuous_playback.set(to.continuous_playback, change.now);
            }
            if is_updated {
                record.mark_updated(change.now);
            }
            if is_updated || is_other_playback { change.save_folder(&record) } else { Ok(()) }
        })
    }

    /// Puts a folder or a book into `parent`, or at the top, with everything in it.
    pub fn move_folder(&self, id: Uuid, parent: Option<Uuid>) -> Result<()> {
        self.change(|change| {
            let mut folders = FolderRecord::all(change)?;
            for id in [Some(id), parent].into_iter().flatten() {
                if !folders.iter().any(|folder| folder.id == id) {
                    return Err(Error::FolderDeleted);
                }
            }
            let before = Hierarchy::new(&folders);
            if !before.can_move(id, parent) {
                return Err(Error::MoveNotPossible);
            }
            let places: Vec<_> = folders.iter().map(|folder| before.parent(folder.id)).collect();
            let now = change.now;
            let moved = folders.iter_mut().find(|folder| folder.id == id).expect("it was found above");
            if moved.parent_id == parent {
                return Ok(());
            }
            moved.move_into(parent, now);
            change.save_folder(moved)?;
            // The move can open a ring, and the link that was passed over in it would then move another folder.
            let after = Hierarchy::new(&folders);
            let stay = |(folder, place): (&FolderRecord, Option<Uuid>)| {
                let drifts = folder.id != id && after.parent(folder.id) != place && folder.parent_id != place;
                drifts.then_some((folder.id, place))
            };
            let stay: Vec<_> = folders.iter().zip(places).filter_map(stay).collect();
            for (id, place) in stay {
                let mut record = folder(change, id)?;
                record.move_into(place, now);
                change.save_folder(&record)?;
            }
            Ok(())
        })
    }

    /// Sets what the book is spoken with. Audio made with something else becomes outdated.
    pub fn set_speech(&self, id: Uuid, speech: Speech) -> Result<()> {
        let speech = speech.normalized()?;
        self.change(|change| {
            let mut record = folder(change, id)?;
            match &mut record.speech {
                Some(stored) => stored.choose(speech, change.now),
                None => record.speech = Some(Json(Dated { value: speech, at: Some(change.now) })),
            }
            change.save_folder(&record)
        })
    }
}

impl Speech {
    /// Speeds go in steps of 0.05: the same choice always gives the same number.
    pub(crate) fn normalized(self) -> Result<Self> {
        let speed = (self.speed * 20.0).round() / 20.0;
        if speed.is_finite() && speed > 0.0 { Ok(Self { speed, ..self }) } else { Err(Error::InvalidNumber) }
    }
}

// Entries.
impl Library {
    /// Adds a Markdown entry at the end of the folder.
    pub fn add_entry(&self, folder_id: Uuid, title: String, body: &str) -> Result<Uuid> {
        let text = project(ContentKind::Markdown, body.as_bytes())?;
        self.change(|change| {
            if folder(change, folder_id)?.is_imported_book() {
                return Err(Error::MoveNotPossible);
            }
            let position = next_position(change, folder_id)?;
            let mut record =
                EntryRecord::new(Uuid::new_v4(), folder_id, title, ContentKind::Markdown, position, change.now);
            record.set_source(change, body.as_bytes(), &text)?;
            change.changes.entries.insert(record.id);
            change.note_activity(folder_id)?;
            Ok(record.id)
        })
    }

    /// Adds a text or Markdown file at the end of the folder, with its directives, which a recording will need. The title is the one the file gives itself, else `name`, the
    /// one the user knows the file by, without its extension.
    pub fn add_text_file(&self, folder_id: Uuid, file: &Path, name: &str) -> Result<Uuid> {
        let source = decode_text(&fs::read(file)?)?.replace("\r\n", "\n").replace('\r', "\n");
        let title = header_title(&source).ok().flatten();
        let name = Path::new(name).file_stem().map_or(name.into(), |stem| stem.to_string_lossy().into_owned());
        self.add_entry(folder_id, title.unwrap_or(name), &source)
    }

    /// Changes an entry's title or text; none leaves it as it is, and what it has already is no change. What becomes of the audio is said at
    /// `EntryRecord::change_text`: without the user's consent an edit that would cost a recording fails with
    /// `RecordingWouldBeLost`.
    pub fn edit_entry(
        &self,
        id: Uuid,
        title: Option<TextChange>,
        body: Option<TextChange>,
        deleting_recording: bool,
    ) -> Result<()> {
        self.change(|change| {
            let mut record = entry(change, id)?;
            let mut is_updated = false;
            if let Some(body) = body {
                if record.kind != ContentKind::Markdown {
                    return Err(Error::ReadOnly);
                }
                let source = record.source(change)?;
                body.check(std::str::from_utf8(&source).map_err(|_| Error::DamagedText)?)?;
                if source != body.to.as_bytes() {
                    change.edit = record.change_text(change, &body.to, deleting_recording)?.map(|edit| (id, edit));
                    change.changes.notes.insert(id);
                    is_updated = true;
                }
            }
            if let Some(title) = title {
                title.check(&record.title)?;
                is_updated |= title.to != record.title;
                record.title = title.to;
            }
            if !is_updated {
                return Ok(());
            }
            record.mark_text_updated(change.now);
            change.save_entry(&record)
        })
    }

    /// Puts an entry at the end of another folder, with its text, audio, notes and place. The chapters of an imported book
    /// stay in it.
    pub fn move_entry(&self, id: Uuid, to: Uuid) -> Result<()> {
        self.change(|change| {
            let target = folder(change, to)?;
            let mut record = entry(change, id)?;
            if folder(change, record.folder_id)?.is_imported_book() || target.kind == FolderKind::Book {
                return Err(Error::MoveNotPossible);
            }
            if record.folder_id == to {
                return Ok(());
            }
            change.changes.folders.insert(record.folder_id);
            record.move_into(to, next_position(change, to)?, change.now);
            change.save_entry(&record)?;
            change.note_activity(to)
        })
    }

    /// Stores the order of a folder's entries. Those that `order` does not name, such as one that came meanwhile, follow
    /// as they were. No change of a version, like a move: a text edited elsewhere meanwhile stays.
    pub fn order_entries(&self, folder_id: Uuid, order: &[Uuid]) -> Result<()> {
        self.change(|change| {
            if folder(change, folder_id)?.is_imported_book() {
                return Err(Error::MoveNotPossible);
            }
            let mut entries = entries_of(change, folder_id)?;
            entries.sort_by_key(|entry| order.iter().position(|&id| id == entry.id).unwrap_or(usize::MAX));
            let latest = entries.iter().filter_map(|entry| entry.sort_order.at).max();
            let (at, id) = (Some(Time::after(change.now, latest)), Some(Uuid::new_v4()));
            for (position, entry) in (0..).zip(&mut entries) {
                entry.sort_order = Json(SortOrder { position, at, id });
                change.save_entry(entry)?;
            }
            change.changes.folders.insert(folder_id);
            Ok(())
        })
    }

    pub fn set_finished(&self, id: Uuid, is_finished: bool) -> Result<()> {
        self.change(|change| {
            let mut record = entry(change, id)?;
            let at = Time::after(change.now, record.finished.at);
            *record.finished = Dated { value: is_finished.then_some(at), at: Some(at) };
            change.save_entry(&record)
        })
    }
}

// The place of the user.
impl Library {
    /// The user opened an entry to read it, or it began to play: a collection resumes at it. A book has its reading place.
    pub fn set_last_entry(&self, id: Uuid) -> Result<()> {
        self.change(|change| {
            let mut folder = folder(change, entry(change, id)?.folder_id)?;
            if folder.kind == FolderKind::Book || folder.last_entry.value == Some(id) {
                return Ok(());
            }
            folder.last_entry.set(Some(id), change.now);
            change.save_folder(&folder)
        })
    }

    /// The user read to `offset` in the text with identity `text`, or chose that place. In a book it becomes the reading
    /// place of the book too. A place in a text that was edited meanwhile moves with the edit.
    ///
    /// The place the entry has keeps its date, or it would win over a later one of another device. But only while it is newer
    /// than the seconds: chosen again after listening, it is where the audio starts.
    pub fn save_reading_place(&self, id: Uuid, offset: u32, text: &TextIdentity) -> Result<()> {
        self.change(|change| {
            let mut record = entry(change, id)?;
            let edits = self.edits.lock().unwrap_or_else(PoisonError::into_inner);
            let offset = offset_now(&record, offset, text, &edits).ok_or(Error::OtherText)?;
            let whole = record.projection(change)?;
            let offset = floor_offset(whole.text(), offset);
            // The end of the text would mean that it was played through: the last character instead.
            let own = floor_offset(whole.text(), offset.min(record.text_length.saturating_sub(1)));
            let position = record.position();
            let is_same = position.place.as_ref().is_some_and(|place| place.offset == own);
            if !(is_same && position.text_is_newer()) {
                let (text, at) = (record.text.0.clone(), position.next_date(change.now));
                record.place = Some(Json(Place { offset: own, text, at }));
                record.save(change)?;
                change.changes.places.insert(id);
            }
            // Also at the same place: that of the book can be in another chapter.
            change.move_book_place(&record, offset)
        })
    }

    /// The user listened to `seconds` of the audio with the hash `audio`, which lasts `duration`, when that is known. What a
    /// player still says of audio that was replaced meanwhile is `OtherAudio`: its seconds mean nothing in the new one.
    pub fn save_listened(&self, id: Uuid, audio: &str, seconds: f64, duration: Option<f64>) -> Result<()> {
        if !(seconds.is_finite() && seconds >= 0.0) {
            return Err(Error::InvalidNumber);
        }
        self.change(|change| {
            let mut record = entry(change, id)?;
            if record.audio.as_ref().is_none_or(|own| own.hash != audio) {
                return Err(Error::OtherAudio);
            }
            let mut position = record.position();
            let (words, text) = (record.words(change)?, record.projection(change)?);
            let at = position.next_date(change.now);
            position.listen(seconds, audio, duration, &words, &text, at);
            let offset = position.place.as_ref().map(|place| place.offset);
            record.set_position(position);
            record.save(change)?;
            change.changes.places.insert(id);
            offset.map_or(Ok(()), |offset| change.move_book_place(&record, offset))
        })
    }

    /// Where playback of the entry's audio starts; none means its beginning.
    pub fn start_time(&self, id: Uuid) -> Result<Option<f64>> {
        self.read(|store| {
            let record = entry(store, id)?;
            let Some(audio) = &record.audio else { return Ok(None) };
            let words = record.words(store)?;
            Ok(record.position().start(&audio.hash, is_in_book(store, &record)?, &words, record.text_length))
        })
    }

    /// Where a place made in the text with identity `made_in` is now. A reader that shows an entry while it is edited keeps
    /// its place with it.
    pub fn current_offset(&self, id: Uuid, offset: u32, made_in: &TextIdentity) -> Result<Option<u32>> {
        // Held while the entry is read: a new text and its edit are seen together.
        let edits = self.edits.lock().unwrap_or_else(PoisonError::into_inner);
        let record = self.read(|store| entry(store, id))?;
        Ok(offset_now(&record, offset, made_in, &edits))
    }
}

/// Itself in the same text, else carried over the last edit, or to its start when the edit touched the place, else the place
/// that came with the new text.
fn offset_now(
    record: &EntryRecord,
    offset: u32,
    made_in: &TextIdentity,
    edits: &HashMap<Uuid, TextEdit>,
) -> Option<u32> {
    if *made_in == *record.text {
        return Some(offset.min(record.text_length));
    }
    if let Some(edit) = edits.get(&record.id).filter(|edit| edit.from == *made_in) {
        return Some(edit.map(koro_book::Utf16Range::new(offset, 0)).map_or(edit.prefix, |range| range.location));
    }
    record.position().place.map(|place| place.offset)
}

impl Change<'_> {
    /// The user read or listened to the entry at `offset`. An auxiliary chapter opens on its own and holds no place of the
    /// book.
    fn move_book_place(&mut self, entry: &EntryRecord, offset: u32) -> Result<()> {
        let mut folder = folder(self, entry.folder_id)?;
        folder.note_activity(self.now);
        if folder.kind == FolderKind::Book && entry.is_primary {
            let stored = folder.reading_place.as_ref();
            let is_same = stored.is_some_and(|stored| {
                stored.entry == entry.id && stored.place.offset == offset && stored.place.text == *entry.text
            });
            if !is_same {
                let at = Time::after(self.now, stored.map(|stored| stored.place.at));
                let place = Place { offset, text: entry.text.0.clone(), at };
                folder.reading_place = Some(Json(BookPlace { entry: entry.id, place }));
            }
        }
        self.save_folder(&folder)
    }
}

// Notes.
impl Library {
    pub fn add_note(&self, new: NewNote) -> Result<Uuid> {
        self.change(|change| {
            let entry = entry(change, new.entry)?;
            if new.text != *entry.text {
                return Err(Error::OtherText);
            }
            let length = new.end_offset.checked_sub(new.start_offset).filter(|&length| length > 0);
            let range = Span { location: new.start_offset, length: length.ok_or(Error::OutsideText)? };
            let text = entry.projection(change)?;
            let record = NoteRecord {
                id: Uuid::new_v4(),
                entry_id: entry.id,
                quote: slice(text.text(), range).ok_or(Error::OutsideText)?.into(),
                comment: new.comment,
                range: Some(Json(range)),
                text: Json(new.text),
                created_at: change.now,
                updated_at: change.now,
                version: 1,
                observed_version: 0,
            };
            record.save(change)?;
            change.changes.notes.insert(entry.id);
            Ok(record.id)
        })
    }

    pub fn set_comment(&self, id: Uuid, comment: TextChange) -> Result<()> {
        self.change(|change| {
            let mut record = note(change, id)?;
            comment.check(&record.comment)?;
            if record.comment != comment.to {
                record.comment = comment.to;
                record.mark_updated(change.now);
                record.save(change)?;
                change.changes.notes.insert(record.entry_id);
            }
            Ok(())
        })
    }

    pub fn delete_note(&self, id: Uuid) -> Result<()> {
        self.change(|change| {
            let record = note(change, id)?;
            Tombstone::alone(id, ItemKind::Note, record.version, change.now).save(change)?;
            change.execute("DELETE FROM notes WHERE id = ?", [id])?;
            change.changes.notes.insert(record.entry_id);
            Ok(())
        })
    }
}

impl EntryRecord {
    /// An entry without its text, which `set_source` gives it.
    pub fn new(id: Uuid, folder: Uuid, title: String, kind: ContentKind, position: i64, now: Time) -> Self {
        Self {
            id,
            folder_id: folder,
            moved_at: None,
            title,
            kind,
            created_at: now,
            updated_at: now,
            version: 0,
            observed_version: 0,
            text_version: 0,
            text_updated_at: None,
            sort_order: Json(SortOrder { position, at: None, id: None }),
            is_primary: true,
            source_hash: String::new(),
            text: Json(TextIdentity { version: 0, hash: String::new() }),
            text_length: 0,
            finished: Json(Dated::default()),
            place: None,
            listened: None,
            audio: None,
            audio_file: None,
            audio_is_freed: false,
            audio_source: Json(Dated::new(AudioSource::Speech)),
            deleted_recordings: Json(vec![]),
        }
    }
}
