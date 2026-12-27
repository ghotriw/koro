//! Deletions. Each leaves a tombstone, whether or not the device syncs.

use std::collections::HashMap;

use uuid::Uuid;

use crate::change::Change;
use crate::commands::{entries_of, entry};
use crate::error::{Error, Result};
use crate::hierarchy::Hierarchy;
use crate::library::{Library, entries_by_folder};
use crate::records::*;
use crate::store::{Json, Record};
use crate::time::Time;

impl Tombstone {
    /// The deletion of an item by itself, of the version `version`.
    pub fn alone(id: Uuid, kind: ItemKind, version: i64, now: Time) -> Self {
        Self { id, kind, deleted_at: now, version: Some(version + 1), with_folders: Json(vec![]) }
    }

    /// The deletion of an entry with its folder, as `with`.
    pub fn with_folder(entry: &EntryRecord, now: Time) -> Self {
        Self::with(entry.folder_id, entry.id, ItemKind::Entry, entry.version, entry.moved_at, now)
    }

    /// The deletion of an item in the version it has, with the folder it is in: a change made to it elsewhere, such as a
    /// move out of here, is of a higher one and keeps it.
    fn with(folder: Uuid, id: Uuid, kind: ItemKind, version: i64, moved_at: Option<Time>, now: Time) -> Self {
        let deletion = FolderDeletion { folder, version, moved_at };
        Self { id, kind, deleted_at: now, version: None, with_folders: Json(vec![deletion]) }
    }
}

impl Library {
    /// Deletes a folder with everything in it, the folders and books inside too.
    ///
    /// `agreed` is `Folder::members` as it was when the user was asked. If a sync or an import changed what is in it
    /// meanwhile, nothing is deleted.
    pub fn delete_folder(&self, id: Uuid, agreed: u64) -> Result<()> {
        self.change(|change| {
            let folders: HashMap<_, _> =
                FolderRecord::all(change)?.into_iter().map(|folder| (folder.id, folder)).collect();
            if !folders.contains_key(&id) {
                return Err(Error::FolderDeleted);
            }
            let all: Vec<_> = folders.values().cloned().collect();
            let tree = Hierarchy::new(&all);
            if tree.members(id, &entries_by_folder(change)?) != agreed {
                return Err(Error::ContentsChanged);
            }
            for inner in tree.subtree(id) {
                let folder = &folders[&inner];
                let tombstone = match tree.parent(inner).filter(|_| inner != id) {
                    Some(parent) => {
                        Tombstone::with(parent, inner, ItemKind::Folder, folder.version, folder.moved_at, change.now)
                    }
                    None => Tombstone::alone(inner, ItemKind::Folder, folder.version, change.now),
                };
                tombstone.save(change)?;
                for entry in entries_of(change, inner)? {
                    Tombstone::with_folder(&entry, change.now).save(change)?;
                }
                change.remove_folder(folder)?;
            }
            Ok(())
        })
    }

    pub fn delete_entry(&self, id: Uuid) -> Result<()> {
        self.change(|change| {
            let mut record = entry(change, id)?;
            // An imported book keeps its chapters.
            if FolderRecord::find(change, record.folder_id)?.is_some_and(|folder| folder.is_imported_book()) {
                return Err(Error::ReadOnly);
            }
            Tombstone::alone(id, ItemKind::Entry, record.version, change.now).save(change)?;
            change.remove_entry(&mut record)
        })
    }
}

impl Change<'_> {
    /// Deletes the folder and its entries, without the folders inside it. It writes no tombstones.
    pub fn remove_folder(&mut self, folder: &FolderRecord) -> Result<()> {
        for mut entry in entries_of(self, folder.id)? {
            self.remove_belongings(&mut entry)?;
        }
        if let Some(cover) = &folder.cover_file {
            self.replaced.add(self.files.covers.join(cover));
        }
        if folder.is_imported_book() {
            self.replaced.add(self.files.book(folder.id));
        }
        // Its entries and their texts go with it.
        self.execute("DELETE FROM folders WHERE id = ?", [folder.id])?;
        Ok(())
    }

    /// Deletes the entry with its notes. It writes no tombstone.
    pub fn remove_entry(&mut self, entry: &mut EntryRecord) -> Result<()> {
        self.remove_belongings(entry)?;
        self.execute("DELETE FROM entries WHERE id = ?", [entry.id])?;
        Ok(())
    }

    /// The notes get no tombstones: that of the entry covers them, and if the entry comes back they come back with it.
    fn remove_belongings(&mut self, entry: &mut EntryRecord) -> Result<()> {
        entry.discard_file(self);
        self.execute("DELETE FROM notes WHERE entry_id = ?", [entry.id])?;
        Ok(())
    }
}
