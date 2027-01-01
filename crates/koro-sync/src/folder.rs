//! What a sync needs of the place the devices share. Nothing here says what kind of place it is.

use std::path::Path;
use std::time::Duration;

pub type Result<T, E = FolderError> = std::result::Result<T, E>;

/// Files by their names, such as `objects/ab/ab…`, always with `/`. A name is never given other contents, but for an object
/// that was damaged, which is deleted and put again.
pub trait SharedFolder: Send + Sync {
    /// Every file whose name begins with `prefix`, also those whose contents are not on this device yet. A folder with nothing in
    /// it is listed as `devices/`: what belongs there can still be on its way.
    fn list(&self, prefix: &str) -> Result<Vec<SharedFile>>;

    /// Copies the file to `destination`, a path on this device. One that is not here yet is asked for, and comes later:
    /// the call does not wait for it.
    fn copy(&self, name: &str, destination: &Path) -> Result<Copied>;

    /// Others see the file whole or not at all. One of that name that is there already stays.
    fn put(&self, file: &Path, name: &str) -> Result<()>;

    /// A file that is not there is deleted.
    fn delete(&self, name: &str) -> Result<()>;

    /// Returns when something that was asked for may have come, and after `longest` at the latest.
    fn wait(&self, longest: Duration);
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SharedFile {
    pub name: String,
    pub size: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Copied {
    Here,
    Coming,
    Missing,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum FolderError {
    /// The folder is gone, or the system no longer lets the app into it.
    #[error("the shared folder can no longer be opened")]
    AccessLost,
    #[error("the shared folder has no more room")]
    Full,
    #[error("the shared folder failed: {reason}")]
    Failed { reason: String },
}
