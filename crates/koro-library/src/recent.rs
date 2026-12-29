//! What the library knows and the store does not have yet: what the user did last, noted at once and stored by the next
//! change. A note has the date of what was done, and between it and the store the later one holds, whether it is read or
//! stored: both go through `Recent::bring_entry` and `bring_folder`.

use std::collections::HashMap;
use std::ops::Deref;
use std::sync::atomic::Ordering;
use std::sync::{MutexGuard, PoisonError};

use koro_book::{TextEdit, TextIdentity};
use rusqlite::{Connection, Transaction};
use uuid::Uuid;

use crate::commands::{self, offset_in};
use crate::error::{Error, Result};
use crate::library::Library;
use crate::notes::floor_offset;
use crate::position::{Listened, Place};
use crate::records::*;
use crate::store::{Json, Record};
use crate::time::{Dated, Time};

/// What the user did in an entry.
#[derive(Debug, Clone, PartialEq)]
pub enum Progress {
    /// They read to `offset` in the text with identity `text`, or chose that place. In a book it becomes the reading place
    /// of the book too. A place in a text that was edited meanwhile moves with the edit.
    ///
    /// The place the entry has keeps its date, or it would win over a later one of another device. But only while it is
    /// newer than the seconds: chosen again after listening, it is where the audio starts.
    Read { entry: Uuid, offset: u32, text: TextIdentity },
    /// They listened to `seconds` of the audio with the hash `audio`, which lasts `duration`, when that is known. What a
    /// player still says of audio that was replaced meanwhile is `OtherAudio`: its seconds mean nothing in the new one.
    /// `moves_book` is false where the audio was only tried. `place` is where they read meanwhile, when the words of the audio
    /// cannot say it: in the rest of a text that they do not reach.
    Listened {
        entry: Uuid,
        audio: String,
        seconds: f64,
        duration: Option<f64>,
        place: Option<(u32, TextIdentity)>,
        moves_book: bool,
    },
    /// Playback came to `offset` of a chapter. Only the book is there now: the chapter keeps its own place.
    CameTo { entry: Uuid, offset: u32, text: TextIdentity },
    /// They opened the entry to read it, or it began to play: a collection resumes at it. A book has its reading place.
    Opened { entry: Uuid },
    /// It played to its end.
    Finished { entry: Uuid },
    /// What played last on this device, for the next launch; none once the user closed the player.
    Playing { entry: Option<Uuid> },
}

#[derive(Debug, Clone, PartialEq, Default)]
struct EntryNotes {
    place: Option<Place>,
    listened: Option<Listened>,
    finished: Option<Time>,
}

#[derive(Debug, Clone, PartialEq, Default)]
struct FolderNotes {
    active_at: Option<Time>,
    last_entry: Option<Dated<Option<Uuid>>>,
    reading_place: Option<BookPlace>,
}

#[derive(Debug, Clone, Default)]
pub(crate) struct Recent {
    /// The last edit of each text since the library was opened, to carry places made in the text before it.
    pub edits: HashMap<Uuid, TextEdit>,
    entries: HashMap<Uuid, EntryNotes>,
    folders: HashMap<Uuid, FolderNotes>,
    playing: Option<Option<Uuid>>,
}

/// The library at one moment, with what is not stored yet.
pub(crate) struct Reading<'a> {
    store: Transaction<'a>,
    recent: &'a Recent,
}

/// What is stored alone.
impl Deref for Reading<'_> {
    type Target = Connection;
    fn deref(&self) -> &Connection {
        &self.store
    }
}

impl Reading<'_> {
    pub fn edits(&self) -> &HashMap<Uuid, TextEdit> {
        &self.recent.edits
    }

    pub fn find_entry(&self, id: Uuid) -> Result<Option<EntryRecord>> {
        EntryRecord::find(self, id)?.map(|record| self.recent.bring_entry(self, record)).transpose()
    }

    pub fn entry(&self, id: Uuid) -> Result<EntryRecord> {
        self.recent.entry(self, id)
    }

    /// The entries of a folder in their order.
    pub fn entries_of(&self, folder: Uuid) -> Result<Vec<EntryRecord>> {
        let entries = commands::entries_of(self, folder)?;
        entries.into_iter().map(|record| self.recent.bring_entry(self, record)).collect()
    }

    pub fn folder(&self, id: Uuid) -> Result<FolderRecord> {
        self.recent.folder(self, id)
    }

    pub fn folders(&self) -> Result<Vec<FolderRecord>> {
        FolderRecord::all(self)?.into_iter().map(|record| self.recent.bring_folder(self, record)).collect()
    }
}

impl Library {
    /// Locked before the store is read, never after: what is not noted any more is then in what is read.
    pub(crate) fn recent(&self) -> MutexGuard<'_, Recent> {
        self.recent.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Reads the library as it is at one moment. `work` must not read it again.
    pub(crate) fn read<T>(&self, work: impl FnOnce(&Reading) -> Result<T>) -> Result<T> {
        let recent = self.recent();
        let mut store = self.reader.lock().unwrap_or_else(PoisonError::into_inner);
        work(&Reading { store: store.transaction()?, recent: &recent })
    }

    /// Notes what the user did just now, all of it or nothing. It waits for no change that is being made, and everything
    /// that is read from now on has it. `store` keeps it.
    pub fn note(&self, progress: &[Progress]) -> Result<()> {
        let mut recent = self.recent();
        let mut noted = recent.clone();
        let now = self.clock.now();
        let mut store = self.reader.lock().unwrap_or_else(PoisonError::into_inner);
        let store = store.transaction()?;
        for progress in progress {
            noted.note(&store, progress, now)?;
        }
        *recent = noted;
        Ok(())
    }

    /// Whether something was noted that `store` has to keep.
    pub fn has_notes(&self) -> bool {
        self.recent().has_notes()
    }

    /// Stores what was noted. Every other change does the same first. When it fails the notes stay, to be stored later.
    pub fn store(&self) -> Result<()> {
        if self.has_notes() { self.change(|_| Ok(())) } else { Ok(()) }
    }

    /// How many changes were stored since the library was opened, each with what was noted before it. Another number means
    /// that storing has worked meanwhile, also when there are notes again.
    pub fn stored_changes(&self) -> u64 {
        self.stored.load(Ordering::Relaxed)
    }

    /// The entry that played last on this device, while it is here.
    pub fn playing_entry(&self) -> Result<Option<Uuid>> {
        self.read(|store| {
            let stored = || store.query_row("SELECT playing_entry FROM library", [], |row| row.get(0));
            let id: Option<Uuid> = store.recent.playing.map_or_else(stored, Ok)?;
            Ok(id.map(|id| store.find_entry(id)).transpose()?.flatten().map(|entry| entry.id))
        })
    }
}

// Reading and storing.
impl Recent {
    pub fn has_notes(&self) -> bool {
        !self.entries.is_empty() || !self.folders.is_empty() || self.playing.is_some()
    }

    /// Writes the notes into the store. What they are about can be gone.
    pub fn store(&self, store: &Connection) -> Result<()> {
        for &id in self.entries.keys() {
            if let Some(record) = EntryRecord::find(store, id)? {
                self.bring_entry(store, record)?.save(store)?;
            }
        }
        for &id in self.folders.keys() {
            if let Some(record) = FolderRecord::find(store, id)? {
                self.bring_folder(store, record)?.save(store)?;
            }
        }
        if let Some(playing) = self.playing {
            store.execute("UPDATE library SET playing_entry = ?", [playing])?;
        }
        Ok(())
    }

    /// Forgets the notes that were stored, but none that came meanwhile.
    pub fn forget(&mut self, stored: &Self) {
        self.entries.retain(|id, notes| stored.entries.get(id) != Some(notes));
        self.folders.retain(|id, notes| stored.folders.get(id) != Some(notes));
        self.playing.take_if(|playing| stored.playing == Some(*playing));
    }

    /// The record with what was noted later than it was stored.
    fn bring_entry(&self, store: &Connection, mut record: EntryRecord) -> Result<EntryRecord> {
        let Some(notes) = self.entries.get(&record.id) else { return Ok(record) };
        if let Some(place) = &notes.place
            && record.position().place.is_none_or(|stored| place.at > stored.at)
            && let Some(place) = self.carried(store, &record, place)
        {
            record.place = Some(Json(place));
        }
        if let Some(listened) = &notes.listened
            && record.audio.as_ref().is_some_and(|audio| audio.hash == listened.audio)
            && record.listened.as_ref().is_none_or(|stored| stored.audio != listened.audio || listened.at > stored.at)
        {
            record.listened = Some(Json(listened.clone()));
        }
        if notes.finished > record.finished.at {
            *record.finished = Dated { value: notes.finished, at: notes.finished };
        }
        Ok(record)
    }

    fn bring_folder(&self, store: &Connection, mut record: FolderRecord) -> Result<FolderRecord> {
        let Some(notes) = self.folders.get(&record.id) else { return Ok(record) };
        if let Some(active_at) = notes.active_at {
            record.note_activity(active_at);
        }
        if let Some(last_entry) = notes.last_entry.as_ref().filter(|noted| noted.at > record.last_entry.at) {
            record.last_entry = Json(last_entry.clone());
        }
        if let Some(BookPlace { entry, place }) = &notes.reading_place
            && record.reading_place.as_ref().is_none_or(|stored| place.at > stored.place.at)
            && let Some(chapter) = EntryRecord::find(store, *entry)?
            && chapter.folder_id == record.id
            && let Some(place) = self.carried(store, &chapter, place)
        {
            record.reading_place = Some(Json(BookPlace { entry: *entry, place }));
        }
        Ok(record)
    }

    /// The place in the text the entry has now. None when it is not known where it went.
    fn carried(&self, store: &Connection, record: &EntryRecord, place: &Place) -> Option<Place> {
        if place.text == *record.text {
            return Some(place.clone());
        }
        let edit = self.edits.get(&record.id).filter(|edit| edit.from == place.text && edit.to == *record.text)?;
        // A text that cannot be read loses a note, and holds up no change.
        place.moved(edit, &record.projection(store).ok()?)
    }

    fn entry(&self, store: &Connection, id: Uuid) -> Result<EntryRecord> {
        self.bring_entry(store, commands::entry(store, id)?)
    }

    fn folder(&self, store: &Connection, id: Uuid) -> Result<FolderRecord> {
        self.bring_folder(store, commands::folder(store, id)?)
    }
}

// Noting.
impl Recent {
    fn note(&mut self, store: &Connection, progress: &Progress, now: Time) -> Result<()> {
        match progress {
            Progress::Read { entry, offset, text } => self.note_read(store, *entry, *offset, text, now),
            Progress::Listened { entry, audio, seconds, duration, place, moves_book } => {
                self.note_listened(store, *entry, audio, (*seconds, *duration), place.as_ref(), *moves_book, now)
            }
            Progress::CameTo { entry, offset, text } => {
                let record = self.entry(store, *entry)?;
                let offset = offset_in(&record, *offset, text, &self.edits).ok_or(Error::OtherText)?;
                let offset = floor_offset(record.projection(store)?.text(), offset);
                self.move_book_place(store, &record, offset, now)
            }
            Progress::Opened { entry } => {
                let folder = self.folder(store, self.entry(store, *entry)?.folder_id)?;
                if folder.kind != FolderKind::Book && folder.last_entry.value != Some(*entry) {
                    let mut last_entry = folder.last_entry.0;
                    last_entry.set(Some(*entry), now);
                    self.folders.entry(folder.id).or_default().last_entry = Some(last_entry);
                }
                Ok(())
            }
            Progress::Finished { entry } => {
                let record = self.entry(store, *entry)?;
                let at = Time::after(now, record.finished.at);
                self.entries.entry(*entry).or_default().finished = Some(at);
                Ok(())
            }
            Progress::Playing { entry } => {
                self.playing = Some(*entry);
                Ok(())
            }
        }
    }

    fn note_read(&mut self, store: &Connection, id: Uuid, offset: u32, text: &TextIdentity, now: Time) -> Result<()> {
        let record = self.entry(store, id)?;
        let offset = offset_in(&record, offset, text, &self.edits).ok_or(Error::OtherText)?;
        let whole = record.projection(store)?;
        let offset = floor_offset(whole.text(), offset);
        // The end of the text would mean that it was played through: the last character instead.
        let own = floor_offset(whole.text(), offset.min(record.text_length.saturating_sub(1)));
        let position = record.position();
        let is_same = position.place.as_ref().is_some_and(|place| place.offset == own);
        if !(is_same && position.text_is_newer()) {
            let (text, at) = (record.text.0.clone(), position.next_date(now));
            self.entries.entry(id).or_default().place = Some(Place { offset: own, text, at });
        }
        // Also at the same place: that of the book can be in another chapter.
        self.move_book_place(store, &record, offset, now)
    }

    #[expect(clippy::too_many_arguments, reason = "the fields of `Progress::Listened`")]
    fn note_listened(
        &mut self,
        store: &Connection,
        id: Uuid,
        audio: &str,
        (seconds, duration): (f64, Option<f64>),
        read: Option<&(u32, TextIdentity)>,
        moves_book: bool,
        now: Time,
    ) -> Result<()> {
        if !(seconds.is_finite() && seconds >= 0.0) {
            return Err(Error::InvalidNumber);
        }
        let record = self.entry(store, id)?;
        if record.audio.as_ref().is_none_or(|own| own.hash != audio) {
            return Err(Error::OtherAudio);
        }
        let mut position = record.position();
        let at = position.next_date(now);
        let whole = record.projection(store)?;
        position.listen(seconds, audio, duration, &record.words(store)?, &whole, at);
        let mut offset = position.place.as_ref().map(|place| place.offset);
        if let Some((read, text)) = read {
            let read = offset_in(&record, *read, text, &self.edits).ok_or(Error::OtherText)?;
            offset = Some(floor_offset(whole.text(), read));
            // With one date for both, the audio starts at the seconds.
            let own = floor_offset(whole.text(), read.min(record.text_length.saturating_sub(1)));
            position.place = Some(Place { offset: own, text: record.text.0.clone(), at });
        }
        let notes = self.entries.entry(id).or_default();
        notes.listened = position.listened;
        // Without timings the earlier place stays, with its date.
        if let Some(place) = position.place.filter(|place| place.at == at) {
            notes.place = Some(place);
        }
        match offset {
            Some(offset) if moves_book => self.move_book_place(store, &record, offset, now),
            _ => {
                self.note_activity(record.folder_id, now);
                Ok(())
            }
        }
    }

    fn note_activity(&mut self, folder: Uuid, now: Time) {
        let active_at = &mut self.folders.entry(folder).or_default().active_at;
        *active_at = (*active_at).max(Some(now));
    }

    /// The user read or listened to the entry at `offset`. An auxiliary chapter opens on its own and holds no place of the
    /// book.
    fn move_book_place(&mut self, store: &Connection, entry: &EntryRecord, offset: u32, now: Time) -> Result<()> {
        let folder = self.folder(store, entry.folder_id)?;
        self.note_activity(folder.id, now);
        if folder.kind != FolderKind::Book || !entry.is_primary {
            return Ok(());
        }
        let stored = folder.reading_place.as_ref();
        let is_same = stored.is_some_and(|stored| {
            stored.entry == entry.id && stored.place.offset == offset && stored.place.text == *entry.text
        });
        if !is_same {
            let at = Time::after(now, stored.map(|stored| stored.place.at));
            let place = Place { offset, text: entry.text.0.clone(), at };
            self.folders.entry(folder.id).or_default().reading_place = Some(BookPlace { entry: entry.id, place });
        }
        Ok(())
    }
}
