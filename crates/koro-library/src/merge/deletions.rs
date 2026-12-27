//! Which deletions hold. One made with a folder holds only as long as that folder is gone: a folder that outranked its
//! deletion, or came back, has what was in it. The deletion of a folder can be one with a folder too, so this goes from the
//! top down, and is known before a merge changes anything.

use std::collections::{BTreeMap, HashMap, HashSet};

use uuid::Uuid;

use super::Manifest;
use crate::records::*;
use crate::store::Json;
use crate::time::Time;

/// What a deletion is compared with.
#[derive(Debug, Clone, Copy)]
pub struct Standing {
    pub version: i64,
    pub moved_at: Option<Time>,
}

impl FolderRecord {
    pub fn standing(&self) -> Standing {
        Standing { version: self.version, moved_at: self.moved_at }
    }

    /// Where it is, to be compared: the later place holds. Of one moment any, but the same on every device.
    pub fn place(&self) -> (Option<Time>, Option<Uuid>) {
        (self.moved_at, self.parent_id)
    }
}

impl EntryRecord {
    pub fn standing(&self) -> Standing {
        Standing { version: self.version, moved_at: self.moved_at }
    }

    /// As `FolderRecord::place`.
    pub fn folder_place(&self) -> (Option<Time>, Uuid) {
        (self.moved_at, self.folder_id)
    }
}

impl Tombstone {
    /// The greatest version it deletes.
    pub fn strongest(&self) -> i64 {
        self.with_folders.iter().map(|deletion| deletion.version).chain(self.version).max().unwrap_or(i64::MIN)
    }

    /// Whether it deletes an item that stands so. A deletion with a folder does not reach one that was moved since.
    pub fn deletes(&self, item: Standing) -> bool {
        self.version.is_some_and(|version| version >= item.version)
            || self.with_folders.iter().any(|with| with.version >= item.version && with.moved_at >= item.moved_at)
    }

    /// What of it holds when the folders `staying` are here; none when nothing does.
    pub fn holding(&self, staying: &HashSet<Uuid>) -> Option<Self> {
        let mut tombstone = self.clone();
        tombstone.with_folders.retain(|deletion| !staying.contains(&deletion.folder));
        (tombstone.version.is_some() || !tombstone.with_folders.is_empty()).then_some(tombstone)
    }

    /// Both deletions of one item. Neither hides the other: one of a lower version can be the one that still holds later.
    pub fn joined(&self, other: &Self) -> Self {
        // In one order: an unchanged library must say the same again.
        let mut with: BTreeMap<_, i64> = BTreeMap::new();
        for deletion in self.with_folders.iter().chain(&other.with_folders.0) {
            let version = with.entry((deletion.moved_at, deletion.folder)).or_insert(deletion.version);
            *version = deletion.version.max(*version);
        }
        let with_folders = with
            .into_iter()
            .map(|((moved_at, folder), version)| FolderDeletion { folder, version, moved_at })
            .collect();
        Self {
            version: self.version.max(other.version),
            with_folders: Json(with_folders),
            deleted_at: self.deleted_at.max(other.deleted_at),
            ..self.clone()
        }
    }
}

#[derive(Debug, Default)]
pub struct FoldersStaying {
    /// The folders that are here after the merge.
    pub ids: HashSet<Uuid>,
    /// Those of them whose deletion holds, but which stay for an entry that nobody deleted: one side moved it here from a
    /// folder it deleted, the other deleted this one.
    pub rescued: HashSet<Uuid>,
}

struct Open {
    id: Uuid,
    standing: Standing,
    deletion: Tombstone,
}

/// The folders that are here after this library merges `other`. `deleted` are the deletions here.
pub fn folders_staying(
    folders: &HashMap<Uuid, FolderRecord>,
    entries: &HashMap<Uuid, EntryRecord>,
    deleted: &HashMap<Uuid, Tombstone>,
    other: &Manifest,
) -> FoldersStaying {
    let mine: HashMap<_, _> = folders.iter().map(|(&id, folder)| (id, folder.standing())).collect();
    let theirs: HashMap<_, _> = other.folders.iter().map(|folder| (folder.id, folder.standing())).collect();
    let deleted_there: HashMap<_, _> = other.tombstones.iter().map(|t| (t.id, t.clone())).collect();
    // A folder both have stays, whatever the deletions: one has to outrank those of the side that lacks it.
    let mut staying = FoldersStaying::default();
    staying.ids.extend(mine.keys().filter(|id| theirs.contains_key(id)));
    let mut open = vec![];
    for (records, others, deletions) in [(&mine, &theirs, &deleted_there), (&theirs, &mine, deleted)] {
        for (&id, &standing) in records.iter().filter(|(id, _)| !others.contains_key(id)) {
            match deletions.get(&id) {
                Some(deletion) => open.push(Open { id, standing, deletion: deletion.clone() }),
                None => _ = staying.ids.insert(id),
            }
        }
    }
    settle(&mut open, &mut staying.ids);

    // In one order on every device: a folder that is kept can keep what another entry needs.
    let mut records: Vec<_> = other.entries.iter().filter(|entry| entry.kind != ContentKind::Document).collect();
    records.sort_by_key(|entry| entry.id);
    for theirs in records {
        let Some(mine) = entries.get(&theirs.id) else { continue };
        let is_gone = |id| open.iter().any(|folder| folder.id == id);
        if !is_gone(theirs.folder_id) || staying.ids.contains(&mine.folder_id) {
            continue;
        }
        let kept = theirs.folder_place().max(mine.folder_place()).1;
        staying.ids.insert(kept);
        staying.rescued.insert(kept);
        open.retain(|folder| folder.id != kept);
        settle(&mut open, &mut staying.ids);
    }
    staying
}

/// Moves the folders whose deletion does not hold to those that stay. Each round can only void more deletions, so the order
/// does not matter.
fn settle(open: &mut Vec<Open>, staying: &mut HashSet<Uuid>) {
    loop {
        let stays = |folder: &Open| folder.deletion.holding(staying).is_none_or(|d| !d.deletes(folder.standing));
        let found: Vec<_> = open.iter().filter(|folder| stays(folder)).map(|folder| folder.id).collect();
        if found.is_empty() {
            return;
        }
        staying.extend(&found);
        open.retain(|folder| !found.contains(&folder.id));
    }
}
