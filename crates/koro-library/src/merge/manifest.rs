//! What a device says of its library to the others.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs;
use std::path::PathBuf;

use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::error::Result;
use crate::library::Library;
use crate::records::{BookData, BookRecord, ContentKind, EntryRecord, FolderRecord, NoteRecord, Tombstone};
use crate::store::Record;

/// The records of a library, without what is true on its device alone. Texts, timings, audio, covers and what a book is
/// made of are `Objects`, which the records name by their SHA-256.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct Manifest {
    pub(crate) folders: Vec<FolderRecord>,
    pub(crate) entries: Vec<EntryRecord>,
    pub(crate) notes: Vec<NoteRecord>,
    pub(crate) tombstones: Vec<Tombstone>,
    /// The images of every book, which its data names: what is still needed is known without reading that.
    pub(crate) book_images: BTreeMap<Uuid, BTreeSet<String>>,
    /// The audio that others can have. A record is taken without audio that is not among it.
    pub shared_audio: BTreeSet<String>,
}

/// Where the objects are that the devices share. Asked before the merge changes anything, with no lock held.
pub trait Objects {
    fn find(&self, hash: &str) -> Object;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Object {
    /// A file on this device. What is in it is checked against the hash.
    Here(PathBuf),
    /// It exists, and may be here later.
    Coming,
    Missing,
}

/// An object a merge did without. What needs it stayed as it was, and the next merge asks again.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct Need {
    pub is_audio: bool,
    pub hash: String,
}

impl Library {
    /// Looks for the objects of the records that are not here or name others. No lock is held meanwhile.
    pub(super) fn find_objects(&self, published: &Manifest, objects: &dyn Objects) -> Result<HashMap<String, Object>> {
        let (folders, entries) = self.read(|store| Ok((FolderRecord::all(store)?, EntryRecord::all(store)?)))?;
        let folders: HashMap<_, _> = folders.iter().map(|folder| (folder.id, folder)).collect();
        let entries: HashMap<_, _> = entries.iter().map(|entry| (entry.id, entry)).collect();
        let mut found = HashMap::new();
        let mut find = |hash: &str| found.entry(hash.to_owned()).or_insert_with(|| objects.find(hash)).clone();
        for theirs in &published.folders {
            let mine = folders.get(&theirs.id);
            if let Some(hash) = &theirs.cover_hash
                && mine.is_none_or(|mine| mine.cover_hash.as_ref() != Some(hash))
            {
                find(hash);
            }
            if let (None, Some(hash)) = (mine, &theirs.book_data_hash)
                && let Object::Here(path) = find(hash)
                // It is checked when the book is taken. Here it only says what else to look for.
                && let Ok(Ok(data)) = fs::read(path).map(|data| serde_json::from_slice::<BookData>(&data))
            {
                data.resources.iter().for_each(|image| _ = find(&image.hash));
            }
        }
        for theirs in &published.entries {
            let mine = entries.get(&theirs.id);
            // A chapter keeps the document it has.
            let keeps =
                |mine: &&EntryRecord| mine.kind == ContentKind::Document || mine.source_hash == theirs.source_hash;
            if !mine.is_some_and(keeps) {
                find(&theirs.source_hash);
            }
            let Some(audio) = &theirs.audio else { continue };
            let own = mine.and_then(|mine| mine.audio.as_ref());
            if own.is_none_or(|own| own.timings_hash != audio.timings_hash) {
                find(&audio.timings_hash);
            }
            let has_file = mine.is_some_and(|mine| mine.audio_file.is_some());
            if !has_file || own.is_none_or(|own| own.hash != audio.hash) {
                find(&audio.hash);
            }
        }
        Ok(found)
    }

    /// What this device can tell the others, in an order of its own: a library that did not change says the same. No audio is
    /// shared yet.
    pub fn manifest(&self) -> Result<Manifest> {
        self.read(|store| {
            let mut folders = FolderRecord::all(store)?;
            for folder in &mut folders {
                // The one on its way is the later one.
                folder.cover_hash = folder.awaited_cover_hash.take().or(folder.cover_hash.take());
                folder.cover_file = None;
            }
            let mut entries = EntryRecord::all(store)?;
            for entry in &mut entries {
                entry.audio_file = None;
                // Seconds of other audio mean nothing to anybody else.
                let audio = entry.audio.as_ref().map(|audio| &audio.hash);
                entry.listened.take_if(|listened| Some(&listened.audio) != audio);
            }
            let (mut notes, mut tombstones) = (NoteRecord::all(store)?, Tombstone::all(store)?);
            folders.sort_by_key(|folder| folder.id);
            entries.sort_by_key(|entry| entry.id);
            notes.sort_by_key(|note| note.id);
            tombstones.sort_by_key(|tombstone| tombstone.id);
            let images = |book: BookRecord| {
                (book.folder_id, book.data.0.resources.into_iter().map(|image| image.hash).collect())
            };
            Ok(Manifest {
                folders,
                entries,
                notes,
                tombstones,
                book_images: BookRecord::all(store)?.into_iter().map(images).collect(),
                shared_audio: BTreeSet::new(),
            })
        })
    }
}
