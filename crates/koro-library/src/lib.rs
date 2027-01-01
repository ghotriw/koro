//! The library: folders, books, entries, notes and places. SQLite holds what they say, files hold audio, covers and the
//! books' images.
//!
//! Every call blocks the thread it is made on. A change is stored whole or not at all, its files included.

mod audio;
mod change;
mod chosen;
mod commands;
mod delete;
mod error;
mod files;
mod hierarchy;
mod import;
mod jobs;
mod library;
mod lock;
mod merge;
mod notes;
mod notices;
mod playback;
mod position;
mod reading;
mod recent;
mod records;
mod screens;
mod shared;
mod store;
#[cfg(test)]
mod tests;
mod time;
mod timings;

pub use audio::{AgreedAudio, AudioOrigin, NewAudio};
pub use change::Observer;
pub use chosen::{ChosenFile, RecordingFormat, Script};
pub use commands::{CoverChange, FolderProperties, NewNote, TextChange};
pub use error::{Error, Result};
pub use hierarchy::Contents;
pub use import::{ImportObserver, ImportOutcome, ImportRequest, ImportStep};
pub use jobs::{
    BookAudio, ChapterAudio, EntryAudio, Job, JobFailure, JobInput, JobKind, JobTask, Made, Recording, Versions,
};
pub use koro_book::TimedWord;
pub use library::{AudioState, Entry, EntryForEditing, Folder, Library, Note, ReadingPlace, TextTarget};
pub use merge::{Manifest, Merged, Need, Object, Objects};
pub use notices::Changes;
pub use playback::{QueueItem, Track, TrackAudio, Whereabouts};
pub use reading::{Marker, ReadingBlock, ReadingBlockKind, ReadingChapter, ReadingSpan, ReadingText, SpanKind};
pub use recent::Progress;
pub use records::{ContentKind, Credit, FolderKind, Speech};
pub use screens::{BookPage, BookRow, NoteSection, NotesScope, OpenText, OpeningPlace};
pub use shared::{NamedObject, Published};
pub use time::Time;
pub use uuid::Uuid;
