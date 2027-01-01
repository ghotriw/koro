//! Shares a library between the devices of one user, through a folder that each of them can reach: in iCloud Drive, or
//! anywhere else an app can list, copy, put and delete files. The plan and its reasons are in `docs/phase-5.md`.
//!
//! ```text
//! library/<library ID>.json             made once, by the device that created the library
//! devices/<device ID>/<SHA-256>.gz      what a device says of its library: its manifest
//! objects/ab/<SHA-256>                  texts, documents, timings, audio, covers, images
//! ```
//!
//! No thread is started here, and every call blocks the one it is made on.

mod clean;
mod disk;
mod fetch;
mod folder;
mod layout;
mod manifest;
mod publish;
mod schedule;
mod sync;
#[cfg(test)]
mod tests;

pub use disk::DiskFolder;
pub use folder::{Copied, FolderError, SharedFile, SharedFolder};
pub use layout::{FolderState, create_library, look};
pub use schedule::{End, Event, Schedule};
pub use sync::{
    DeviceState, Kept, Options, Outcome, Pace, SeenDevice, Silent, Space, Step, SyncObserver, Wish, others, sync,
};

use koro_library::Uuid;

pub type Result<T, E = Error> = std::result::Result<T, E>;

/// Why a sync ended early. It published nothing then. What it had merged stays.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error(transparent)]
    Library(#[from] koro_library::Error),
    #[error(transparent)]
    Folder(#[from] FolderError),
    /// It holds `found`, and this device shares another one.
    #[error("the folder holds another library")]
    OtherLibrary { found: Uuid },
    #[error("the folder holds no library that can be used")]
    NoLibrary(FolderState),
    #[error("the sync was stopped")]
    Cancelled,
}

impl From<std::io::Error> for Error {
    fn from(error: std::io::Error) -> Self {
        Self::Library(error.into())
    }
}
