//! One change to the library that is stored whole or not at all, files included.

use std::collections::HashSet;
use std::ops::Deref;
use std::sync::PoisonError;

use koro_book::TextEdit;
use rusqlite::{Connection, Transaction, TransactionBehavior};
use uuid::Uuid;

use crate::error::Result;
use crate::files::{Files, Replaced, Unfinished};
use crate::library::Library;
use crate::time::Time;

/// What a change touched. The app asks again for what it shows of it; what is gone was deleted.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Changes {
    /// Also when only the place of the user in them is another.
    pub folders: HashSet<Uuid>,
    /// Added, deleted, moved, or changed in their title, text or audio.
    pub entries: HashSet<Uuid>,
    /// Entries where only the place of the user is another. It is saved often.
    pub places: HashSet<Uuid>,
    /// Entries whose notes changed.
    pub notes: HashSet<Uuid>,
}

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
    pub changes: Changes,
    /// What the change did to the text of an entry.
    pub edit: Option<(Uuid, TextEdit)>,
}

impl Deref for Change<'_> {
    type Target = Connection;
    fn deref(&self) -> &Connection {
        &self.store
    }
}

impl Library {
    /// Runs `work` and stores what it did. If either fails nothing is changed, and the files it added are removed. The
    /// files it replaced go only once the store no longer names them.
    pub(crate) fn change<T>(&self, work: impl FnOnce(&mut Change) -> Result<T>) -> Result<T> {
        let (result, changes) = {
            let mut store = self.writer.lock().unwrap_or_else(PoisonError::into_inner);
            let mut change = Change {
                store: store.transaction_with_behavior(TransactionBehavior::Immediate)?,
                files: &self.files,
                now: Time::now(),
                added: Unfinished::default(),
                replaced: Replaced::default(),
                changes: Changes::default(),
                edit: None,
            };
            let result = work(&mut change)?;
            let Change { store, added, replaced, changes, edit, .. } = change;
            checkpoint("before the commit");
            // Known together with the new text, and before anybody is told of it.
            let mut edits = edit.is_some().then(|| self.edits.lock().unwrap_or_else(PoisonError::into_inner));
            store.commit()?;
            if let (Some(edits), Some((entry, edit))) = (&mut edits, edit) {
                edits.insert(entry, edit);
            }
            drop(edits);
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
