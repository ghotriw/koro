//! One `Library` at a time for each folder. Another one would take the files of an import that is not stored yet for files
//! that nothing names.

use std::collections::BTreeSet;
use std::fs::File;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use crate::error::{Error, Result};

/// The libraries open in this process.
static OPEN: Mutex<BTreeSet<PathBuf>> = Mutex::new(BTreeSet::new());

/// Held as long as the library is open.
pub struct Lock {
    root: PathBuf,
    /// Keeps other processes out. The system lets go of it when the process ends, however it ends.
    _file: Option<File>,
}

impl Lock {
    pub fn take(root: &Path) -> Result<Self> {
        // One name for a folder, whichever way it is reached.
        let root = root.canonicalize()?;
        if !OPEN.lock().unwrap_or_else(PoisonError::into_inner).insert(root.clone()) {
            return Err(Error::InUse);
        }
        // From here on the drop gives the folder back.
        let mut lock = Self { root, _file: None };
        // An app on iOS is one process, and the system can end one that holds a file lock while it is suspended.
        if cfg!(not(target_os = "ios")) {
            let file = File::create(lock.root.join("library.lock"))?;
            file.try_lock().map_err(|error| match error {
                std::fs::TryLockError::WouldBlock => Error::InUse,
                std::fs::TryLockError::Error(error) => error.into(),
            })?;
            lock._file = Some(file);
        }
        Ok(lock)
    }
}

impl Drop for Lock {
    fn drop(&mut self) {
        // The file first: who finds the folder free must be able to lock it.
        self._file = None;
        OPEN.lock().unwrap_or_else(PoisonError::into_inner).remove(&self.root);
    }
}
