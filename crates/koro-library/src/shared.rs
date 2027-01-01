//! What a sync needs of the library beside the merge: the objects its records name, this device's ID, and what this device
//! published.

use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{ErrorKind, Write};
use std::path::{Path, PathBuf};

use koro_book::{hash_of_file, sha256_hex};
use rusqlite::{Connection, OptionalExtension};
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
    -- Objects of the shared folder that no device names, and since when this one has seen them like that.
    CREATE TABLE IF NOT EXISTS unneeded (hash TEXT PRIMARY KEY, since INTEGER NOT NULL) STRICT;
    -- The looks for them: of which shared library, the first since the last long gap, and the last.
    CREATE TABLE IF NOT EXISTS looks (library BLOB NOT NULL, first INTEGER NOT NULL, last INTEGER NOT NULL) STRICT;
";

/// A folder can list a file for a while after it was deleted. So long it is known as this device's own.
const REMEMBERED: i64 = 30 * DAY;
const DAY: i64 = 24 * 3_600_000;
/// So long an object has to be seen unneeded. Its own age says nothing: it can arrive before the manifest that names it.
const GRACE: i64 = 7 * DAY;
/// Nothing may arrive while the app is closed for long, and what came meanwhile needs some time after that.
const LONGEST_GAP: i64 = DAY;
const WARM_UP: i64 = 30 * 60_000;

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
            // Or its images would seem to be needed by nobody.
            && (self.folders.iter())
                .all(|folder| folder.book_data_hash.is_none() || self.book_images.contains_key(&folder.id))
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
            change.is_merge = true;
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

    /// Takes the objects of a shared library that nobody needs now. Returns those that an earlier look had found, and those that have
    /// not been needed for long enough.
    pub fn watch_unneeded(
        &self,
        shared: Uuid,
        hashes: &HashSet<String>,
        now: Time,
    ) -> Result<(HashSet<String>, HashSet<String>)> {
        self.change(|change| {
            let looks = change.query_row("SELECT first, last FROM looks WHERE library = ?", [shared], |row| {
                Ok((row.get::<_, Time>(0)?, row.get::<_, Time>(1)?))
            });
            let looks = looks.optional()?;
            if looks.is_none() {
                change.execute("DELETE FROM unneeded", [])?;
            }
            // Also when the clock was set back.
            let goes_on = |last: Time| (0..=LONGEST_GAP).contains(&(now.0 - last.0));
            let first = looks.filter(|&(_, last)| goes_on(last)).map_or(now, |(first, _)| first);
            change.execute("DELETE FROM looks", [])?;
            change.execute("INSERT INTO looks VALUES (?, ?, ?)", (shared, first, now))?;

            let mut query = change.prepare("SELECT hash, since FROM unneeded")?;
            let known = query.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?;
            let known = known.collect::<rusqlite::Result<HashMap<String, Time>>>()?;
            for hash in known.keys().filter(|hash| !hashes.contains(*hash)) {
                change.execute("DELETE FROM unneeded WHERE hash = ?", [hash])?;
            }
            for hash in hashes {
                // A clock that was set back must not keep one for ever.
                let sql = "INSERT INTO unneeded VALUES (?1, ?2) ON CONFLICT DO UPDATE SET since = min(since, ?2)";
                change.execute(sql, (hash, now))?;
            }
            let is_due = |since: &Time| now.0 - since.0 >= GRACE && now.0 - first.0 >= WARM_UP;
            let known: HashMap<_, _> = known.into_iter().filter(|(hash, _)| hashes.contains(hash)).collect();
            let due = known.iter().filter(|(_, since)| is_due(since)).map(|(hash, _)| hash.clone()).collect();
            Ok((known.into_keys().collect(), due))
        })
    }

    /// After they were deleted: one that is put again begins anew.
    pub fn forget_unneeded(&self, hashes: &[String]) -> Result<()> {
        self.change(|change| {
            for hash in hashes {
                change.execute("DELETE FROM unneeded WHERE hash = ?", [hash])?;
            }
            Ok(())
        })
    }
}
