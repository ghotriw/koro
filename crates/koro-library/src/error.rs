//! Why a call failed. Nothing was changed then.

use koro_book::{DocumentError, ImportError, TranscriptError};

pub type Result<T, E = Error> = std::result::Result<T, E>;

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("the folder was deleted meanwhile")]
    FolderDeleted,
    #[error("the entry was deleted meanwhile")]
    EntryDeleted,
    #[error("the note was deleted meanwhile")]
    NoteDeleted,
    #[error("this cannot be moved there")]
    MoveNotPossible,
    /// What the user agreed to delete is not what is there now.
    #[error("what is in the folder has just changed, so nothing was deleted")]
    ContentsChanged,
    #[error("the text of a book cannot be edited")]
    ReadOnly,
    /// What the user changed is no longer what they saw. They are asked before the other change is lost.
    #[error("it was changed elsewhere meanwhile")]
    ChangedMeanwhile,
    /// A place or a range was made in a text the entry no longer has.
    #[error("the text has changed meanwhile")]
    OtherText,
    /// The seconds were measured in audio the entry no longer has.
    #[error("the audio was replaced meanwhile")]
    OtherAudio,
    #[error("the place is not in the text")]
    OutsideText,
    /// Asked before an edit costs a recording, which may be the only copy.
    #[error("nothing in the new text matches the recording")]
    RecordingWouldBeLost { recording: String },
    /// It would be stored as nothing, and what it belongs to could not be read again.
    #[error("the number is not one that can be stored")]
    InvalidNumber,
    #[error("the audio has no word timings that fit the text")]
    UnusableTimings,
    #[error("audio from a file of the user's may exist in one copy only, so it cannot be freed")]
    NotGenerated,
    /// It would be spoken in place of the recording that was chosen for it.
    #[error("a recording was chosen for the entry")]
    FileIsChosen,
    /// Bytes that have to be free.
    #[error("not enough free space: {needed} bytes")]
    NoSpace { needed: u64 },
    #[error("the entry has no audio file on this device")]
    NoAudioFile,
    #[error("the text is missing")]
    MissingText,
    /// The bytes are not those the entry recorded.
    #[error("the text is damaged")]
    DamagedText,
    #[error(transparent)]
    UnreadableDocument(#[from] DocumentError),
    /// The store was made by another version of Koro, or is no store of Koro. It was left as it is; `start_over` replaces
    /// it.
    #[error("the library has format {found}, this version of Koro uses format {}", crate::store::FORMAT)]
    OtherFormat { found: i64 },
    #[error(transparent)]
    UnreadableText(#[from] TranscriptError),
    /// Asked before a recording is aligned with the text of an entry, by its title.
    #[error("“{entry}”, {reason}")]
    Directives { entry: String, reason: TranscriptError },
    /// Another `Library` has this folder open, here or in another process.
    #[error("the library is open already")]
    InUse,
    #[error(transparent)]
    Import(#[from] ImportError),
    #[error("the library could not be read or stored: {0}")]
    Database(#[from] rusqlite::Error),
    #[error(transparent)]
    Io(#[from] std::io::Error),
}

impl Error {
    pub fn is_cancelled(&self) -> bool {
        matches!(self, Self::Import(ImportError::Cancelled))
    }

    /// No room is left on the device.
    pub fn is_out_of_space(&self) -> bool {
        match self {
            Self::NoSpace { .. } => true,
            Self::Database(error) => error.sqlite_error_code() == Some(rusqlite::ErrorCode::DiskFull),
            Self::Io(error) | Self::Import(ImportError::Io(error)) => {
                matches!(error.kind(), std::io::ErrorKind::StorageFull | std::io::ErrorKind::QuotaExceeded)
            }
            _ => false,
        }
    }
}
