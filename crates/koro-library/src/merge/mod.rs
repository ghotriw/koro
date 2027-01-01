//! Merges what another device says of its library into this one. The rules give the same library on every device, whichever
//! merges first; `tests/convergence.rs` runs them on three devices in every order.
//!
//! - **Records:** the higher version wins, then the later `updated_at`, then the greater contents. Of an entry the greater
//!   count of text edits, then the later text, then the later `updated_at`.
//! - **Values with a date of their own** go by that date, whatever the versions of their records.
//! - **Deletions** win over a record of the same version or a lower one; see `deletions`.
//!
//! The records are one change of the library: a read that fails leaves nothing of it. What it lacks an object for stays as
//! it was, version included, and nothing of that is remembered: the next merge works it out again, against what the user has
//! changed meanwhile.

mod books;
mod deletions;
mod entries;
mod manifest;

use std::cmp::Ordering;
use std::collections::{BTreeSet, HashMap, HashSet};
use std::fs;
use std::io::Read;
use std::path::PathBuf;

use koro_book::{TextEdit, sha256_hex};
use uuid::Uuid;

pub use self::manifest::{Manifest, Need, Object, Objects};

use self::deletions::folders_staying;
use crate::change::Change;
use crate::error::{Error, Result};
use crate::files::Unfinished;
use crate::library::Library;
use crate::notes;
use crate::records::*;
use crate::store::{Json, Record};
use crate::time::Dated;

/// What a merge could not take.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Merged {
    /// What could not be had. The next merge asks for it again.
    pub needs: BTreeSet<Need>,
    /// Of the audio among `needs`, by hash, what is to replace a file that is here. The record waits for it.
    pub replacing: BTreeSet<String>,
    /// Entries whose recording here goes with neither the text nor the recording of the other device. Both stay as they are
    /// until the user changes one of them.
    pub blocked: BTreeSet<Uuid>,
}

/// So many audio files are stored in one change: what has come stays when the app ends.
const AUDIO_AT_ONCE: usize = 16;

impl Library {
    /// Merges what another device published. The records are one change. The audio follows in changes of its own, copied and
    /// checked with no lock held.
    pub fn merge(&self, published: &Manifest, objects: &dyn Objects) -> Result<Merged> {
        // Before the change: whoever finds them may be slow, or use the library.
        let found = self.find_objects(published, objects)?;
        let shared = Shared { found: &found, audio: &published.shared_audio };
        let (mut merged, audio) = self.change(|change| {
            change.is_merge = true;
            let mut merge = Merge::new(self, change, shared, None);
            merge.run(published)?;
            Ok((merge.merged, merge.to_bring))
        })?;
        if audio.is_empty() {
            return Ok(merged);
        }
        let entries: HashMap<_, _> = published.entries.iter().map(|entry| (entry.id, entry)).collect();
        let mut notes: HashMap<Uuid, Vec<NoteRecord>> = HashMap::new();
        for note in &published.notes {
            notes.entry(note.entry_id).or_default().push(note.clone());
        }
        for audio in audio.chunks(AUDIO_AT_ONCE) {
            let brought = |(entry, hash): &(Uuid, String)| Some((*entry, self.bring_audio(found.get(hash)?, hash)?));
            let brought = audio.iter().filter_map(brought).collect();
            let more = self.change(|change| {
                change.is_merge = true;
                let mut merge = Merge::new(self, change, shared, Some(brought));
                for (id, _) in audio {
                    merge.take_audio(entries[id], notes.get(id).map_or(&[], Vec::as_slice))?;
                }
                Ok(merge.merged)
            })?;
            merged.needs.extend(more.needs);
            merged.replacing.extend(more.replacing);
            merged.blocked.extend(more.blocked);
        }
        let needs = &merged.needs;
        merged.replacing.retain(|hash| needs.contains(&Need { is_audio: true, hash: hash.clone() }));
        Ok(merged)
    }

    /// Whether another device says something that a merge did not take, and that the user did not delete here: a later record, such as a text
    /// that does not go with the recording here, or a recording of its own.
    pub fn lacks_something_of(&self, theirs: &Manifest) -> Result<bool> {
        fn lacks<R: Record + Versioned>(
            store: &rusqlite::Connection,
            theirs: &[R],
            id: fn(&R) -> Uuid,
        ) -> Result<bool> {
            for record in theirs {
                let is_lacking = match R::find(store, id(record))? {
                    Some(mine) => is_later(record, &mine),
                    None => !is_deleted(store, id(record))?,
                };
                if is_lacking {
                    return Ok(true);
                }
            }
            Ok(false)
        }
        fn is_deleted(store: &rusqlite::Connection, id: Uuid) -> Result<bool> {
            Ok(Tombstone::find(store, id)?.is_some())
        }
        self.read(|store| {
            for entry in theirs.entries.iter().filter(|entry| entry.has_recording()) {
                let hash = |entry: &EntryRecord| entry.audio.as_ref().map(|audio| audio.hash.clone());
                let mine = EntryRecord::find(store, entry.id)?;
                if mine.is_some_and(|mine| hash(&mine) != hash(entry) && !entry.recording_is_deleted_by(&mine)) {
                    return Ok(true);
                }
            }
            // They go with their entry, without a deletion of their own.
            let mut notes = vec![];
            for note in &theirs.notes {
                if EntryRecord::find(store, note.entry_id)?.is_some() || !is_deleted(store, note.entry_id)? {
                    notes.push(note.clone());
                }
            }
            Ok(lacks(store, &theirs.folders, |folder| folder.id)?
                || lacks(store, &theirs.entries, |entry| entry.id)?
                || lacks(store, &notes, |note| note.id)?)
        })
    }

    /// Copies audio into the library. None when that fails, as on a full disk, or when it is not the audio its name says.
    fn bring_audio(&self, object: &Object, hash: &str) -> Option<BroughtAudio> {
        let Object::Here(path) = object else { return None };
        let mut file = Unfinished::default();
        let copy = || -> std::io::Result<(String, PathBuf)> {
            // An object has no name but its hash, so the kind of its container is told by its first bytes.
            let mut start = vec![];
            fs::File::open(path)?.take(4).read_to_end(&mut start)?;
            let name = format!("{}.{}", Uuid::new_v4(), if start == b"caff" { "caf" } else { "m4a" });
            let destination = self.files.audio.join(&name);
            file.add(destination.clone());
            fs::copy(path, &destination)?;
            crate::files::sync(&destination)?;
            Ok((name, destination))
        };
        let (name, copied) = { copy }().ok()?;
        // The copy, not what it was made from: that can change or go at any time.
        let found = fs::File::open(copied).and_then(|mut copied| koro_book::hash_of_file(&mut copied));
        found.is_ok_and(|found| found == hash).then(|| BroughtAudio { hash: hash.into(), name, file })
    }
}

/// Audio that is in the folder of the library, but not yet of any entry. It goes when nobody takes it.
struct BroughtAudio {
    hash: String,
    name: String,
    file: Unfinished,
}

#[derive(Clone, Copy)]
struct Shared<'m> {
    /// What was found of the objects this merge can need. One that is not in it was not looked for, since the library changed
    /// meanwhile: the next merge asks for it.
    found: &'m HashMap<String, Object>,
    audio: &'m BTreeSet<String>,
}

struct Merge<'m, 'c> {
    library: &'m Library,
    change: &'m mut Change<'c>,
    shared: Shared<'m>,
    /// By entry.
    brought: HashMap<Uuid, BroughtAudio>,
    /// Audio that is here is only noted in `to_bring`.
    brings_later: bool,
    to_bring: Vec<(Uuid, String)>,
    merged: Merged,
    /// Entries and books whose later record could not be taken now.
    waiting: HashSet<Uuid>,
    /// Entries that got another text, with what was done to it.
    edits: HashMap<Uuid, TextEdit>,
}

fn by_id<R: Clone>(records: &[R], id: impl Fn(&R) -> Uuid) -> HashMap<Uuid, R> {
    records.iter().map(|record| (id(record), record.clone())).collect()
}

impl<'m, 'c> Merge<'m, 'c> {
    /// Without `brought` audio that is here is noted, to be brought after this change.
    fn new(
        library: &'m Library,
        change: &'m mut Change<'c>,
        shared: Shared<'m>,
        brought: Option<HashMap<Uuid, BroughtAudio>>,
    ) -> Self {
        Self {
            library,
            change,
            shared,
            brings_later: brought.is_none(),
            brought: brought.unwrap_or_default(),
            to_bring: vec![],
            merged: Merged::default(),
            waiting: HashSet::new(),
            edits: HashMap::new(),
        }
    }

    /// Gives one entry the audio that was brought for it, with all that waited for it. The library can have changed
    /// meanwhile, so the entry is compared again. Nothing else is read.
    fn take_audio(&mut self, theirs: &EntryRecord, notes: &[NoteRecord]) -> Result<()> {
        let Some(mine) = EntryRecord::find(self.change, theirs.id)? else { return Ok(()) };
        self.merge_entry_or_leave(mine, theirs, false)?;
        let mine = NoteRecord::select(self.change, "WHERE entry_id = ?", [theirs.id])?;
        self.merge_notes(notes, mine, &HashMap::new())?;
        self.change.edits.extend(self.edits.drain());
        Ok(())
    }

    fn run(&mut self, published: &Manifest) -> Result<()> {
        let folders = by_id(&FolderRecord::all(self.change)?, |folder| folder.id);
        let entries = by_id(&EntryRecord::all(self.change)?, |entry| entry.id);
        let mut deleted = by_id(&Tombstone::all(self.change)?, |tombstone| tombstone.id);
        let staying = folders_staying(&folders, &entries, &deleted, published);

        // Of the deletions only those that hold are merged: not those with a folder that stays.
        let mut remote = published.clone();
        remote.tombstones = published
            .tombstones
            .iter()
            .filter(|tombstone| !staying.rescued.contains(&tombstone.id))
            .filter_map(|tombstone| tombstone.holding(&staying.ids))
            .collect();
        // A folder that stays for an entry outranks its deletion on every device.
        for folder in &mut remote.folders {
            if let Some(deletion) = deleted.get(&folder.id).filter(|_| staying.rescued.contains(&folder.id)) {
                folder.version = folder.version.max(deletion.strongest()) + 1;
            }
        }
        for id in &staying.rescued {
            if deleted.remove(id).is_some() {
                self.drop_tombstone(*id)?;
            }
            let deletion = published.tombstones.iter().find(|tombstone| tombstone.id == *id);
            if let (Some(mut folder), Some(deletion)) = (folders.get(id).cloned(), deletion) {
                folder.version = folder.version.max(deletion.strongest());
                folder.mark_updated(self.change.now);
                folder.save(self.change)?;
            }
        }
        // The deletions here that hold no more. Those of a book's chapters go with the book's own, once it is here.
        let mut here = staying.ids;
        here.retain(|id| {
            folders.contains_key(id) || !remote.folders.iter().any(|f| f.id == *id && f.is_imported_book())
        });
        for (id, tombstone) in &mut deleted {
            match tombstone.holding(&here) {
                None => self.drop_tombstone(*id)?,
                Some(holding) if holding != *tombstone => holding.save(self.change)?,
                Some(_) => {}
            }
        }

        let remote_entries = by_id(&remote.entries, |entry| entry.id);
        let deletions = by_id(&remote.tombstones, |tombstone| tombstone.id);
        let left = self.merge_folders(&remote, &remote_entries, &deletions)?;
        self.merge_entries(&remote_entries, &deletions, &left)?;
        // After the entries, so that its chapter has the text this merge brings.
        for theirs in &remote.folders {
            self.take_reading_place(theirs)?;
        }
        // After the entries too: those that are deleted took their notes along.
        self.merge_notes(&remote.notes, NoteRecord::all(self.change)?, &deletions)?;
        self.merge_tombstones(&remote.tombstones)?;
        self.change.edits.extend(self.edits.drain());
        Ok(())
    }

    fn drop_tombstone(&mut self, id: Uuid) -> Result<()> {
        self.change.execute("DELETE FROM tombstones WHERE id = ?", [id])?;
        Ok(())
    }

    // Objects.

    /// What is in an object. One that is not here, or is damaged, is needed.
    fn content(&mut self, hash: &str) -> Option<Vec<u8>> {
        let found = match self.shared.found.get(hash) {
            Some(Object::Here(path)) => fs::read(path).ok().filter(|content| sha256_hex(content) == hash),
            _ => None,
        };
        if found.is_none() {
            self.merged.needs.insert(Need { is_audio: false, hash: hash.into() });
        }
        found
    }

    // Folders.

    /// Returns the folders that are here afterwards.
    fn merge_folders(
        &mut self,
        remote: &Manifest,
        entries: &HashMap<Uuid, EntryRecord>,
        deletions: &HashMap<Uuid, Tombstone>,
    ) -> Result<HashSet<Uuid>> {
        let theirs = by_id(&remote.folders, |folder| folder.id);
        let mut gone = vec![];
        let mut left = HashSet::new();
        for mut mine in FolderRecord::all(self.change)? {
            if let Some(theirs) = theirs.get(&mine.id) {
                self.take_folder(theirs, &mut mine)?;
                mine.save(self.change)?;
            } else if deletions.get(&mine.id).is_some_and(|deletion| deletion.deletes(mine.standing())) {
                gone.push(mine);
                continue;
            }
            left.insert(mine.id);
        }
        for theirs in &remote.folders {
            if left.contains(&theirs.id) || gone.iter().any(|folder| folder.id == theirs.id) {
                continue;
            }
            let deletion = Tombstone::find(self.change, theirs.id)?;
            if deletion.is_some_and(|deletion| deletion.deletes(theirs.standing())) {
                continue;
            }
            let mut new = theirs.clone();
            // The one it has here is none yet.
            new.awaited_cover_hash = new.cover_hash.take();
            // Until its chapter is here.
            new.reading_place = None;
            if theirs.is_imported_book() {
                let chapters: Vec<_> = remote.entries.iter().filter(|entry| entry.folder_id == theirs.id).collect();
                if !self.add_book(&new, &chapters)? {
                    self.waiting.insert(theirs.id);
                    self.waiting.extend(chapters.iter().map(|chapter| chapter.id));
                    continue;
                }
            }
            self.find_cover(&mut new)?;
            new.save(self.change)?;
            self.drop_tombstone(new.id)?;
            left.insert(new.id);
        }
        // Once every folder that comes is here: an entry of a deleted one can have been moved there.
        for folder in &gone {
            self.delete_folder(folder, entries, deletions, &left)?;
        }
        Ok(left)
    }

    fn take_folder(&mut self, theirs: &FolderRecord, mine: &mut FolderRecord) -> Result<()> {
        if is_later(theirs, mine) {
            mine.name.clone_from(&theirs.name);
            mine.icon.clone_from(&theirs.icon);
            mine.kind = theirs.kind;
            mine.sort_position = theirs.sort_position;
            mine.credits = theirs.credits.clone();
            mine.language.clone_from(&theirs.language);
            mine.description.clone_from(&theirs.description);
            mine.version = theirs.version;
            mine.updated_at = theirs.updated_at;
            if theirs.cover_hash.is_none() {
                self.change.set_cover(mine, None);
            } else {
                // The one here is shown until the other arrives.
                mine.awaited_cover_hash =
                    theirs.cover_hash.clone().filter(|hash| mine.cover_hash.as_ref() != Some(hash));
            }
        }
        // Whenever a record names it: this merge brought the name, or an earlier one that had no file.
        if mine.awaited_cover_hash == theirs.cover_hash {
            self.find_cover(mine)?;
        }
        if theirs.place() > mine.place() {
            (mine.moved_at, mine.parent_id) = theirs.place();
        }
        mine.continuous_playback.merge(&theirs.continuous_playback);
        mine.last_entry.merge(&theirs.last_entry);
        mine.note_activity(theirs.last_activity_at);
        match (&mut mine.speech, &theirs.speech) {
            (Some(mine), Some(theirs)) => mine.merge(theirs),
            (mine @ None, theirs) => mine.clone_from(theirs),
            (Some(_), None) => {}
        }
        Ok(())
    }

    /// Gives the folder the cover it waits for, when it is here, also as that of another folder.
    fn find_cover(&mut self, folder: &mut FolderRecord) -> Result<()> {
        let Some(hash) = folder.awaited_cover_hash.clone() else { return Ok(()) };
        let own = FolderRecord::select(self.change, "WHERE cover_hash = ? AND cover_file IS NOT NULL", [&hash])?.pop();
        let own = own.and_then(|folder| fs::read(self.change.files.covers.join(folder.cover_file?)).ok());
        let image = own.filter(|image| sha256_hex(image) == hash).or_else(|| self.content(&hash));
        if let Some(image) = image {
            match self.change.add_cover(&image) {
                Ok(cover) => self.change.set_cover(folder, Some(cover)),
                // As on a full disk.
                Err(Error::Io(_)) => _ = self.merged.needs.insert(Need { is_audio: false, hash }),
                Err(error) => return Err(error),
            }
        }
        Ok(())
    }

    /// Deletes a folder without the folders inside: those are deleted by themselves, and one that the other device did not
    /// know, or that was changed since, is then at the top (`Hierarchy`).
    ///
    /// An entry that the other device has in another folder was moved, there or here, and goes to that folder: nobody
    /// deleted it. One that it did not know, or knew in an older version, goes with the folder: it gets a tombstone of its
    /// own version, which the others then take.
    fn delete_folder(
        &mut self,
        folder: &FolderRecord,
        entries: &HashMap<Uuid, EntryRecord>,
        deletions: &HashMap<Uuid, Tombstone>,
        left: &HashSet<Uuid>,
    ) -> Result<()> {
        for mut entry in EntryRecord::select(self.change, "WHERE folder_id = ?", [folder.id])? {
            if let Some(theirs) = entries.get(&entry.id).filter(|theirs| left.contains(&theirs.folder_id)) {
                entry.take_place(theirs);
                // Moved here into the deleted folder: that move is taken back on every device.
                if entry.folder_id == folder.id {
                    entry.move_into(theirs.folder_id, theirs.sort_order.position, self.change.now);
                }
                entry.save(self.change)?;
            } else if !deletions.get(&entry.id).is_some_and(|deletion| deletion.deletes(entry.standing())) {
                Tombstone::with_folder(&entry, self.change.now).save(self.change)?;
            }
        }
        self.change.remove_folder(folder)
    }

    /// Takes a later place in a book, whole, and only when it means something here: in a chapter of the flow, and made in
    /// the text that chapter has.
    fn take_reading_place(&mut self, theirs: &FolderRecord) -> Result<()> {
        let Some(place) = &theirs.reading_place else { return Ok(()) };
        let Some(mut mine) = FolderRecord::find(self.change, theirs.id)? else { return Ok(()) };
        let date = |place: &Json<BookPlace>| (place.place.at, place.entry, place.place.offset);
        if mine.reading_place.as_ref().map(date) >= Some(date(place)) {
            return Ok(());
        }
        let chapter = EntryRecord::find(self.change, place.entry)?;
        if chapter.is_some_and(|c| c.folder_id == mine.id && c.is_primary && *c.text == place.place.text) {
            mine.reading_place = Some(place.clone());
            mine.save(self.change)?;
        }
        Ok(())
    }

    // Notes.

    fn merge_notes(
        &mut self,
        remote: &[NoteRecord],
        mine: Vec<NoteRecord>,
        deletions: &HashMap<Uuid, Tombstone>,
    ) -> Result<()> {
        // An exact place from the other device first: only what has none is then looked for in a new text.
        let mut changed: BTreeSet<Uuid> = self.edits.keys().copied().collect();
        let theirs = by_id(remote, |note| note.id);
        let mine = by_id(&mine, |note| note.id);
        for note in mine.values().filter(|note| !theirs.contains_key(&note.id)) {
            if deletions.get(&note.id).is_some_and(|deletion| deletion.strongest() >= note.version) {
                self.change.execute("DELETE FROM notes WHERE id = ?", [note.id])?;
            }
        }
        for theirs in theirs.values() {
            // Its range is in the text that comes later.
            if self.waiting.contains(&theirs.entry_id) {
                continue;
            }
            // The deletion of an entry covers its notes.
            let Some(entry) = EntryRecord::find(self.change, theirs.entry_id)? else { continue };
            let mut note = theirs.clone();
            if let Some(mine) = mine.get(&theirs.id) {
                let (wins, loses) = (is_later(theirs, mine), is_later(mine, theirs));
                if !wins {
                    note = mine.clone();
                }
                // A place follows from the text and moves no version, so it is taken apart from the rest. One made in the very
                // text that is here is exact. Else the one here: what was done to its text can be known.
                let is_exact = |note: &NoteRecord| *note.text == *entry.text && note.range.is_some();
                // Two that are exact can differ, when the quote is there twice: that of the later note, else the one further on.
                let rank = |note: &NoteRecord| {
                    let range = note.range.as_ref().map(|range| (range.location, range.length));
                    (range, note.text.version, note.text.hash.clone())
                };
                let takes_place = match (is_exact(theirs), is_exact(mine)) {
                    (true, true) => wins || !loses && rank(theirs) > rank(mine),
                    // Not one that was looked for already.
                    (false, false) => mine.range.is_none() && theirs.text != mine.text && rank(theirs) > rank(mine),
                    (is_exact, _) => is_exact,
                };
                let place = if takes_place { theirs } else { mine };
                (note.range, note.text) = (place.range.clone(), place.text.clone());
                if note == *mine {
                    continue;
                }
            } else {
                let deletion = Tombstone::find(self.change, theirs.id)?;
                if deletion.is_some_and(|deletion| deletion.strongest() >= theirs.version) {
                    continue;
                }
                self.drop_tombstone(theirs.id)?;
            }
            note.save(self.change)?;
            changed.insert(note.entry_id);
        }
        for id in changed {
            if let Some(entry) = EntryRecord::find(self.change, id)? {
                match entry.projection(self.change) {
                    Ok(text) => {
                        let known = self.library.recent().edits.get(&id).cloned();
                        let edits: Vec<_> = known.into_iter().chain(self.edits.get(&id).cloned()).collect();
                        notes::reanchor(self.change, id, &text, &edits)?;
                    }
                    // Its notes wait for it to be readable.
                    Err(Error::DamagedText | Error::MissingText) => {}
                    Err(error) => return Err(error),
                }
            }
        }
        Ok(())
    }

    // Deletions.

    fn merge_tombstones(&mut self, remote: &[Tombstone]) -> Result<()> {
        let mut live: HashSet<Uuid> = HashSet::new();
        for table in [FolderRecord::TABLE, EntryRecord::TABLE, NoteRecord::TABLE] {
            let mut query = self.change.prepare(&format!("SELECT id FROM {table}"))?;
            for id in query.query_map([], |row| row.get(0))? {
                live.insert(id?);
            }
        }
        for theirs in remote {
            // What is here outranked it, or came back.
            if live.contains(&theirs.id) || self.waiting.contains(&theirs.id) {
                continue;
            }
            match Tombstone::find(self.change, theirs.id)? {
                Some(mine) => mine.joined(theirs).save(self.change)?,
                None => theirs.save(self.change)?,
            }
        }
        Ok(())
    }
}

/// A record that is taken or left whole.
trait Versioned {
    /// Of two copies the greater one holds. First what says which is later. Then, so that every device takes the same, what a
    /// merge takes whole: something that a device keeps, or has under another name while a file is on its way, would make
    /// one side win at every merge.
    fn order(&self) -> impl Ord + '_;
}

impl Versioned for FolderRecord {
    fn order(&self) -> impl Ord + '_ {
        let is_book = self.kind == FolderKind::Book;
        let cover = self.awaited_cover_hash.as_ref().or(self.cover_hash.as_ref());
        let contents = (&self.name, &self.icon, self.sort_position, is_book, &self.language, &self.description, cover);
        (self.version, self.updated_at, contents)
    }
}

impl Versioned for EntryRecord {
    /// The version counts last. It is kept for deletions, and stays when an older record takes a newer text: audio that was
    /// then made for that text would lose to it.
    fn order(&self) -> impl Ord + '_ {
        // A chapter keeps the document it has.
        let source = (self.kind == ContentKind::Markdown).then_some(&self.source_hash);
        let audio = self.audio.as_ref().and_then(|audio| serde_json::to_string(audio).ok());
        ((self.text_version, self.text_updated_at), (self.updated_at, self.version), (&self.title, source, audio))
    }
}

impl Versioned for NoteRecord {
    fn order(&self) -> impl Ord + '_ {
        (self.version, self.updated_at, (self.entry_id, &self.quote, &self.comment))
    }
}

/// Whether `record` is taken in place of `other`. The same answer on every device.
fn is_later<R: Versioned>(record: &R, other: &R) -> bool {
    record.order() > other.order()
}

impl<T: serde::Serialize + Clone> Dated<T> {
    /// Takes a value that was set later on another device. Of one moment the greater one: any, but the same on both.
    fn merge(&mut self, other: &Self) {
        let written = |dated: &Self| serde_json::to_string(&dated.value).unwrap_or_default();
        let order = other.at.cmp(&self.at).then_with(|| written(other).cmp(&written(self)));
        if other.at.is_some() && order == Ordering::Greater {
            self.clone_from(other);
        }
    }
}
