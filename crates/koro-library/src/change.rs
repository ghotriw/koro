//! One change to the library that is stored whole or not at all, files included.

use std::collections::HashMap;
use std::ops::Deref;
use std::sync::PoisonError;
use std::sync::atomic::Ordering;

use koro_book::TextEdit;
use rusqlite::{Connection, Transaction, TransactionBehavior};
use uuid::Uuid;

use crate::error::Result;
use crate::files::{Files, Replaced, Unfinished};
use crate::library::Library;
use crate::notices::{self, Changes};
use crate::time::Time;

/// Told after a change is stored, on the thread of the call that made it. No lock is held.
pub trait Observer: Send + Sync {
    fn changed(&self, changes: Changes);
}

/// A change that is being made: the store, and the files that depend on it.
pub struct Change<'a> {
    store: Transaction<'a>,
    pub files: &'a Files,
    pub now: Time,
    pub added: Unfinished,
    pub replaced: Replaced,
    /// What the change did to the texts of entries.
    pub edits: HashMap<Uuid, TextEdit>,
    /// What it stores comes from another device.
    pub is_merge: bool,
}

impl Deref for Change<'_> {
    type Target = Connection;
    fn deref(&self) -> &Connection {
        &self.store
    }
}

impl Library {
    /// Stores what was noted, runs `work` and stores what it did. If any of it fails nothing is changed, the notes stay, and
    /// the files it added are removed. The files it replaced go only once the store no longer names them.
    pub(crate) fn change<T>(&self, work: impl FnOnce(&mut Change) -> Result<T>) -> Result<T> {
        let (result, changes) = {
            let mut store = self.writer.lock().unwrap_or_else(PoisonError::into_inner);
            let mut change = Change {
                store: store.transaction_with_behavior(TransactionBehavior::Immediate)?,
                files: &self.files,
                now: self.clock.now(),
                added: Unfinished::default(),
                replaced: Replaced::default(),
                edits: HashMap::new(),
                is_merge: false,
            };
            // First: a new text, other audio and a merge find the last place of the user.
            let noted = self.recent().clone();
            noted.store(&change)?;
            let result = work(&mut change)?;
            let Change { store, added, mut replaced, edits, files, is_merge, .. } = change;
            notices::gone_files(&store)?.iter().for_each(|file| replaced.add(files.chosen.join(file)));
            let mut changes = notices::take(&store)?;
            changes.are_merged = is_merge && changes != Changes::default();
            checkpoint("before the commit");
            // An edit is known together with the new text, and before anybody is told of it.
            let recent = (!edits.is_empty()).then(|| self.recent());
            store.commit()?;
            self.stored.fetch_add(1, Ordering::Relaxed);
            let mut recent = recent.unwrap_or_else(|| self.recent());
            recent.edits.extend(edits);
            recent.forget(&noted);
            drop(recent);
            checkpoint("after the commit");
            added.keep();
            replaced.remove();
            (result, changes)
        };
        if changes != Changes::default() {
            let observer = self.observer.lock().unwrap_or_else(PoisonError::into_inner).clone();
            if let Some(observer) = observer {
                observer.changed(changes);
            }
        }
        Ok(result)
    }
}

/// Where a test ends the process, to see what the next launch finds.
#[cfg(not(test))]
pub fn checkpoint(_: &str) {}

#[cfg(test)]
pub fn checkpoint(name: &str) {
    if std::env::var("KORO_DIE_AT").is_ok_and(|place| place == name) {
        std::process::abort();
    }
}
