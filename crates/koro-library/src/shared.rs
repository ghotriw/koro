//! What a sync needs of the library beside the merge: the objects its records name, this device's ID, and what this device
//! published.

use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{ErrorKind, Write};
use std::path::{Path, PathBuf};

use koro_book::{hash_of_file, sha256_hex};
use rusqlite::Connection;
use uuid::Uuid;

use crate::error::Result;
use crate::library::Library;
use crate::merge::Manifest;
use crate::records::{ContentKind, EntryRecord, FolderRecord};
use crate::store::{Record, value};
use crate::time::Time;

/// Of this device alone. They go with the library: one that is started over, or an older state of it, does not know what
/// was published since, and that is how a sync tells.
const TABLES: &str = "
    CREATE TABLE IF NOT EXISTS sync_device (id BLOB NOT NULL) STRICT;
    CREATE TABLE IF NOT EXISTS published (
        hash TEXT PRIMARY KEY,
        device BLOB NOT NULL,
        contents TEXT NOT NULL,
        deleted_at INTEGER
    ) STRICT;
";

/// A folder can list a file for a while after it was deleted. So long it is known as this device's own.
const REMEMBERED: i64 = 30 * 24 * 3_600_000;

pub fn prepare(store: &Connection) -> Result<()> {
    store.execute_batch(TABLES)?;
    store.execute("INSERT INTO sync_device SELECT ? WHERE NOT EXISTS (SELECT 1 FROM sync_device)", [Uuid::new_v4()])?;
    Ok(())
}

/// A manifest this device put in the folder, or was about to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Published {
    /// Of the file, which is named by it.
    pub hash: String,
    /// The ID it had then.
    pub device: Uuid,
    /// The hash of what it says, its date left out.
    pub contents: String,
    pub is_deleted: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Kind {
    Source,
    Timings,
    Cover,
    Image,
    BookData,
    Audio,
}

/// Contents that a record names by their SHA-256.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NamedObject {
    pub hash: String,
    /// The folder or the entry whose record names it.
    pub owner: Uuid,
    kind: Kind,
}

impl NamedObject {
    pub fn is_audio(&self) -> bool {
        self.kind == Kind::Audio
    }

    /// Without it nobody can take the record.
    pub fn is_required(&self) -> bool {
        !matches!(self.kind, Kind::Audio | Kind::Cover)
    }
}

impl Manifest {
    /// Everything the records name, the audio last.
    pub fn objects(&self) -> Vec<NamedObject> {
        let mut named = vec![];
        let mut add = |kind, owner, hash: &String| named.push(NamedObject { hash: hash.clone(), owner, kind });
        for entry in &self.entries {
            add(Kind::Source, entry.id, &entry.source_hash);
            entry.audio.iter().for_each(|audio| add(Kind::Timings, entry.id, &audio.timings_hash));
        }
        for folder in &self.folders {
            folder.cover_hash.iter().for_each(|hash| add(Kind::Cover, folder.id, hash));
        }
        for (book, images) in &self.book_images {
            images.iter().for_each(|hash| add(Kind::Image, *book, hash));
        }
        for folder in &self.folders {
            folder.book_data_hash.iter().for_each(|hash| add(Kind::BookData, folder.id, hash));
        }
        for entry in &self.entries {
            entry.audio.iter().for_each(|audio| add(Kind::Audio, entry.id, &audio.hash));
        }
        named
    }

    /// Takes out records whose contents cannot be had here: nobody could take them, and one that is not named changes nothing
    /// on the other devices. A book is taken whole, so it goes with any of its chapters. Returns all that went.
    pub fn leave_out(&mut self, owners: &HashSet<Uuid>) -> HashSet<Uuid> {
        let mut out = owners.clone();
        for entry in &self.entries {
            if entry.kind == ContentKind::Document && out.contains(&entry.id) {
                out.insert(entry.folder_id);
            }
        }
        out.extend(
            self.entries
                .iter()
                .filter(|entry| out.contains(&entry.folder_id))
                .map(|entry| entry.id)
                .collect::<Vec<_>>(),
        );
        self.folders.retain(|folder| !out.contains(&folder.id));
        self.entries.retain(|entry| !out.contains(&entry.id));
        self.book_images.retain(|book, _| !out.contains(book));
        out
    }

    /// False for one that was damaged or edited: nothing Koro writes names a record twice, or has a version that cannot be
    /// counted on from.
    pub fn is_sound(&self) -> bool {
        fn are_unique(ids: impl Iterator<Item = Uuid>) -> bool {
            let mut seen = HashSet::new();
            ids.into_iter().all(|id| seen.insert(id))
        }
        let versions = (self.folders.iter().map(|folder| folder.version))
            .chain(self.entries.iter().flat_map(|entry| [entry.version, entry.text_version]))
            .chain(self.notes.iter().map(|note| note.version))
            .chain(self.tombstones.iter().flat_map(|tombstone| {
                tombstone.version.into_iter().chain(tombstone.with_folders.iter().map(|with| with.version))
            }));
        are_unique(self.folders.iter().map(|folder| folder.id))
            && are_unique(self.entries.iter().map(|entry| entry.id))
            && are_unique(self.notes.iter().map(|note| note.id))
            && are_unique(self.tombstones.iter().map(|tombstone| tombstone.id))
            && { versions }.all(|version| (0..1 << 53).contains(&version))
    }
}

impl Library {
    /// Writes what the record names to `destination`. False when it is not here, or is not what its hash says: then there is
    /// nothing at `destination`.
    pub fn copy_object(&self, object: &NamedObject, destination: &Path) -> Result<bool> {
        enum Found {
            Bytes(Vec<u8>),
            File(PathBuf),
        }
        let owner = object.owner;
        let found = self.read(|store| {
            let bytes = |sql| Ok::<_, crate::Error>(value(store, sql, owner)?.map(Found::Bytes));
            Ok(match object.kind {
                Kind::Source => bytes("SELECT source FROM texts WHERE entry_id = ?")?,
                Kind::Timings => bytes("SELECT words FROM timings WHERE entry_id = ?")?,
                Kind::BookData => bytes("SELECT CAST(data AS BLOB) FROM books WHERE folder_id = ?")?,
                Kind::Image => Some(Found::File(self.files.book(owner).join(&object.hash))),
                Kind::Cover => {
                    let name = FolderRecord::find(store, owner)?.and_then(|folder| folder.cover_file);
                    name.map(|name| Found::File(self.files.covers.join(name)))
                }
                Kind::Audio => {
                    let name = EntryRecord::find(store, owner)?.and_then(|entry| entry.audio_file);
                    name.map(|name| Found::File(self.files.audio.join(name)))
                }
            })
        })?;
        let is_whole = match found {
            None => return Ok(false),
            Some(Found::Bytes(bytes)) => {
                if sha256_hex(&bytes) != object.hash {
                    return Ok(false);
                }
                File::create(destination)?.write_all(&bytes)?;
                true
            }
            Some(Found::File(file)) => match fs::copy(file, destination) {
                // It went with a change made meanwhile.
                Err(error) if error.kind() == ErrorKind::NotFound => return Ok(false),
                copied => {
                    copied?;
                    hash_of_file(&mut File::open(destination)?)? == object.hash
                }
            },
        };
        if !is_whole {
            fs::remove_file(destination)?;
        }
        Ok(is_whole)
    }

    /// Entries whose audio file is gone from the disk ask for it again, where `can_come` says that it can be had by its hash.
    pub fn ask_for_lost_audio(&self, can_come: &dyn Fn(&str) -> bool) -> Result<()> {
        let is_lost = |entry: &EntryRecord| {
            let is_gone = entry.audio_file.as_ref().is_some_and(|name| !self.files.audio.join(name).exists());
            is_gone && entry.audio.as_ref().is_some_and(|audio| can_come(&audio.hash))
        };
        if !self.read(|store| Ok(EntryRecord::all(store)?.iter().any(is_lost)))? {
            return Ok(());
        }
        self.change(|change| {
            for mut entry in EntryRecord::all(change)?.into_iter().filter(is_lost) {
                entry.audio_file = None;
                entry.save(change)?;
            }
            Ok(())
        })
    }

    /// The name of this device among those that share the library.
    pub fn sync_device(&self) -> Result<Uuid> {
        self.read(|store| Ok(store.query_row("SELECT id FROM sync_device", [], |row| row.get(0))?))
    }

    /// Takes another ID, when the one it has is used by another state or a copy of this library. What was published stays known.
    pub fn renew_sync_device(&self) -> Result<Uuid> {
        let id = Uuid::new_v4();
        self.change(|change| Ok(change.execute("UPDATE sync_device SET id = ?", [id])?))?;
        Ok(id)
    }

    /// What this library knows to have published, under any ID.
    pub fn published(&self) -> Result<Vec<Published>> {
        self.read(|store| {
            let mut query =
                store.prepare_cached("SELECT hash, device, contents, deleted_at IS NOT NULL FROM published")?;
            let rows = query.query_map([], |row| {
                Ok(Published { hash: row.get(0)?, device: row.get(1)?, contents: row.get(2)?, is_deleted: row.get(3)? })
            })?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })
    }

    /// Before the file is in the folder: one that is there and not noted is not this library's.
    pub fn note_published(&self, hash: &str, contents: &str) -> Result<()> {
        self.change(|change| {
            let device: Uuid = change.query_row("SELECT id FROM sync_device", [], |row| row.get(0))?;
            change
                .execute("INSERT INTO published (hash, device, contents) VALUES (?, ?, ?)", (hash, device, contents))?;
            Ok(())
        })
    }

    /// After the files were deleted from the folder.
    pub fn note_unpublished(&self, hashes: &[String]) -> Result<()> {
        self.change(|change| {
            for hash in hashes {
                change.execute("UPDATE published SET deleted_at = ? WHERE hash = ?", (change.now, hash))?;
            }
            change.execute("DELETE FROM published WHERE deleted_at < ?", [Time(change.now.0 - REMEMBERED)])?;
            Ok(())
        })
    }
}
