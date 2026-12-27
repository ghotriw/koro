//! The tree the folders make: the one place that says what is inside what.
//!
//! A stored parent does not always lead anywhere: it may not have arrived yet, may have been deleted elsewhere, or may be
//! a book, and folders moved into each other on two devices make a ring. A folder without a usable parent is at the top.
//! A ring opens at its folder with the least ID, so that every device shows the same tree.

use std::cmp::Reverse;
use std::collections::{HashMap, HashSet};

use uuid::Uuid;

use crate::records::{FolderKind, FolderRecord};
use crate::time::Time;

/// How much is inside a folder, at any depth. The chapters of a book are not counted.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Contents {
    pub folders: u32,
    pub books: u32,
    pub entries: u32,
}

pub struct Hierarchy<'a> {
    folders: HashMap<Uuid, &'a FolderRecord>,
    parents: HashMap<Uuid, Uuid>,
    children: HashMap<Option<Uuid>, Vec<Uuid>>,
    activity: HashMap<Uuid, Time>,
}

impl<'a> Hierarchy<'a> {
    pub fn new(all: &'a [FolderRecord]) -> Self {
        let folders: HashMap<_, _> = all.iter().map(|folder| (folder.id, folder)).collect();
        let mut parents: HashMap<Uuid, Uuid> = all
            .iter()
            .filter_map(|folder| {
                let parent = folders.get(&folder.parent_id?)?;
                (parent.kind != FolderKind::Book).then_some((folder.id, parent.id))
            })
            .collect();
        for id in ring_openings(&parents) {
            parents.remove(&id);
        }

        let mut children: HashMap<Option<Uuid>, Vec<Uuid>> = HashMap::new();
        for folder in all {
            children.entry(parents.get(&folder.id).copied()).or_default().push(folder.id);
        }
        let mut tree = Self { folders, parents, children, activity: HashMap::new() };

        // From the leaves up, so that a folder is complete before its parent takes its date.
        let mut activity: HashMap<_, _> = all.iter().map(|folder| (folder.id, folder.last_activity_at)).collect();
        for id in tree.walk(tree.children(None).to_vec()).into_iter().rev() {
            if let Some(parent) = tree.parents.get(&id) {
                let date = activity[&id];
                let own = activity.get_mut(parent).expect("a parent is a folder");
                *own = date.max(*own);
            }
        }
        // What was read, listened to or added last comes first.
        for list in tree.children.values_mut() {
            list.sort_by_key(|id| {
                let folder = tree.folders[id];
                (Reverse(activity[id]), folder.sort_position, folder.created_at, folder.id)
            });
        }
        tree.activity = activity;
        tree
    }

    /// What is directly in the folder; `None` is the top.
    pub fn children(&self, folder: Option<Uuid>) -> &[Uuid] {
        self.children.get(&folder).map_or(&[], Vec::as_slice)
    }

    pub fn parent(&self, folder: Uuid) -> Option<Uuid> {
        self.parents.get(&folder).copied()
    }

    /// The folder and everything inside it, each before what is in it.
    pub fn subtree(&self, folder: Uuid) -> Vec<Uuid> {
        self.walk(vec![folder])
    }

    /// Every folder, each before what is in it.
    pub fn all(&self) -> Vec<Uuid> {
        self.walk(self.children(None).to_vec())
    }

    fn walk(&self, mut found: Vec<Uuid>) -> Vec<Uuid> {
        let mut next = 0;
        while next < found.len() {
            found.extend_from_slice(self.children(Some(found[next])));
            next += 1;
        }
        found
    }

    /// When something in the folder was last used, at any depth.
    pub fn last_activity(&self, folder: Uuid) -> Time {
        self.activity[&folder]
    }

    /// `entries` are those directly in each folder.
    pub fn contents(&self, folder: Uuid, entries: &HashMap<Uuid, Vec<Uuid>>) -> Contents {
        let mut contents = Contents::default();
        for id in self.subtree(folder) {
            let is_inside = u32::from(id != folder);
            if self.folders[&id].kind == FolderKind::Book {
                contents.books += is_inside;
            } else {
                contents.folders += is_inside;
                contents.entries += entries.get(&id).map_or(0, |entries| entries.len() as u32);
            }
        }
        contents
    }

    /// A number for exactly the folders, books and entries in the folder, at any depth. Counts can stay the same while one
    /// entry goes and another comes.
    pub fn members(&self, folder: Uuid, entries: &HashMap<Uuid, Vec<Uuid>>) -> u64 {
        // IDs are random, so their sum is another one for other IDs, and it does not depend on an order.
        let number = |id: &Uuid| {
            let (high, low) = id.as_u64_pair();
            high.rotate_left(32) ^ low
        };
        let inside = self.subtree(folder);
        let entries = inside.iter().filter_map(|id| entries.get(id)).flatten();
        inside.iter().skip(1).chain(entries).map(number).fold(0, u64::wrapping_add)
    }

    /// Whether the folder may be put into `parent`: not into a book, itself or what is inside it.
    pub fn can_move(&self, folder: Uuid, parent: Option<Uuid>) -> bool {
        let Some(parent) = parent else { return true };
        if self.folders.get(&parent).is_none_or(|parent| parent.kind == FolderKind::Book) {
            return false;
        }
        std::iter::successors(Some(parent), |&id| self.parent(id)).all(|id| id != folder)
    }
}

/// The folder with the least ID of every ring.
fn ring_openings(parents: &HashMap<Uuid, Uuid>) -> Vec<Uuid> {
    let mut openings = vec![];
    let mut visited = HashSet::new();
    for &start in parents.keys() {
        let mut path = vec![];
        let mut next = Some(start);
        while let Some(id) = next
            && visited.insert(id)
        {
            path.push(id);
            next = parents.get(&id).copied();
        }
        // The walk came back to its own path, not to one walked before.
        if let Some(ring) = next.and_then(|next| path.iter().position(|&id| id == next)) {
            openings.extend(path[ring..].iter().min());
        }
    }
    openings
}
