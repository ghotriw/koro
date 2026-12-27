//! What the store says about folders, entries and notes. A sync and a backup will carry these fields, so each says how
//! two devices agree on it: with the record's `version`, or by a date of its own.

use koro_book::TextIdentity;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::audio::{Audio, AudioSource};
use crate::error::Result;
use crate::position::{Listened, Place};
use crate::store::{Json, record, words};
use crate::time::{Dated, Time};

words! {
    /// Decides the screen, the progress and what comes next, and nothing else.
    FolderKind {
        Collection = "collection",
        Book = "book",
    }
}

words! {
    /// How the source of an entry's text is read.
    ContentKind {
        Markdown = "markdown",
        /// A chapter document. It is read-only.
        Document = "document",
    }
}

words! {
    ItemKind {
        Folder = "folder",
        Entry = "entry",
        Note = "note",
    }
}

record! {
    FolderRecord in "folders" {
        id: Uuid,
        name: String,
        icon: String,
        kind: FolderKind,
        created_at: Time,
        updated_at: Time,
        version: i64,
        /// The greatest version known of it, of another device or a deletion. The next change here goes beyond it.
        observed_version: i64,
        sort_position: i64,
        /// The folder it was put into. It may be missing, a book, or lead back here: read it through `Hierarchy`.
        parent_id: Option<Uuid>,
        /// Dates `parent_id`; none when it was never moved.
        moved_at: Option<Time>,
        /// The name of the cover on this device.
        cover_file: Option<String>,
        cover_hash: Option<String>,
        /// The cover another device gave it, while its file has not arrived. The one here is an older one.
        awaited_cover_hash: Option<String>,
        continuous_playback: Json<Dated<bool>>,
        credits: Json<Vec<Credit>>,
        /// Of the book, a BCP 47 tag.
        language: Option<String>,
        description: Option<String>,
        /// The entry to resume in a collection. A book has its reading place.
        last_entry: Json<Dated<Option<Uuid>>>,
        /// When the user last read, listened to or added something here. The later one holds between devices.
        last_activity_at: Time,
        /// Where the user is in a book.
        reading_place: Option<Json<BookPlace>>,
        /// What a book is spoken with.
        speech: Option<Json<Dated<Speech>>>,
        /// The hash of `BookRecord::data`: whether another device has the same book. None for a folder that is no imported
        /// book; one with it keeps its chapters as they are, whatever its kind.
        book_data_hash: Option<String>,
    }
}

record! {
    EntryRecord in "entries" {
        id: Uuid,
        folder_id: Uuid,
        /// Dates `folder_id`; none when it was never moved.
        moved_at: Option<Time>,
        title: String,
        kind: ContentKind,
        created_at: Time,
        updated_at: Time,
        version: i64,
        observed_version: i64,
        /// Counts the changes of the title and the text. Compared before the version: audio made for a text raises only
        /// that, and never wins over a text edited elsewhere meanwhile.
        text_version: i64,
        text_updated_at: Option<Time>,
        sort_order: Json<SortOrder>,
        /// False for an auxiliary chapter: it is no part of the flow of the book.
        is_primary: bool,
        /// SHA-256 of the source of the text.
        source_hash: String,
        /// The identity of the text and its length in UTF-16, known without reading it.
        text: Json<TextIdentity>,
        text_length: u32,
        /// When it was last heard or read to its end.
        finished: Json<Dated<Option<Time>>>,
        place: Option<Json<Place>>,
        listened: Option<Json<Listened>>,
        audio: Option<Json<Audio>>,
        /// The name of the file of `audio` on this device.
        audio_file: Option<String>,
        /// The user freed the space of the file. It is fetched again only when they ask.
        audio_is_freed: bool,
        audio_source: Json<Dated<AudioSource>>,
        /// The recordings the user deleted or replaced, by hash, once for each time. Another device gives up its recording,
        /// which may be the only one, only to a copy that deleted it once more than it knows of.
        deleted_recordings: Json<Vec<String>>,
    }
}

record! {
    /// A quote the user kept, with a comment.
    NoteRecord in "notes" {
        id: Uuid,
        entry_id: Uuid,
        quote: String,
        comment: String,
        /// None when the quote is no longer in the text.
        range: Option<Json<Span>>,
        /// The text the range was made or last found in.
        text: Json<TextIdentity>,
        created_at: Time,
        updated_at: Time,
        version: i64,
        observed_version: i64,
    }
}

record! {
    BookRecord in "books" {
        folder_id: Uuid,
        data: Json<BookData>,
        /// The name of the imported file in the book's folder, on the device that imported it.
        source_file: Option<String>,
    }
}

record! {
    /// A deletion. It is kept for good: a device that was away would bring back what was deleted.
    Tombstone in "tombstones" {
        id: Uuid,
        kind: ItemKind,
        deleted_at: Time,
        /// The version deleted by itself; none when it only went with a folder.
        version: Option<i64>,
        with_folders: Json<Vec<FolderDeletion>>,
    }
}

/// The deletion of an item with the folder it was in. It holds only as long as that folder is gone.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FolderDeletion {
    pub folder: Uuid,
    pub version: i64,
    /// The item's `moved_at`: a later move put it elsewhere, whatever its version.
    pub moved_at: Option<Time>,
}

/// A name and a role such as `author`, `editor` or `producer`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Credit {
    pub name: String,
    pub role: String,
}

/// The voice names its engine.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Speech {
    pub voice: String,
    pub speed: f64,
}

/// A half-open range of a text in UTF-16.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Span {
    pub location: u32,
    pub length: u32,
}

/// Where the user is in a book: a primary chapter and an offset in its text. It is taken from another device whole.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BookPlace {
    pub entry: Uuid,
    #[serde(flatten)]
    pub place: Place,
}

/// An entry's place among those of its folder. An ordering by the user gives all of them one date and one ID: of two
/// devices that order a folder apart, one order holds whole.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SortOrder {
    pub position: i64,
    /// None until the user orders the folder.
    pub at: Option<Time>,
    pub id: Option<Uuid>,
}

/// What a book is apart from its texts and files. The fields are in the order of their names: equal books give equal
/// JSON, whose hash can be compared.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BookData {
    pub contents: Vec<ContentsItem>,
    pub importer_version: u32,
    pub resources: Vec<ResourceRef>,
    pub source_format: String,
    pub source_hash: String,
    /// Where the paths and fragments of the source went.
    pub source_refs: Vec<SourceRef>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContentsItem {
    pub anchor: Option<String>,
    pub children: Vec<ContentsItem>,
    /// None for a group.
    pub entry: Option<Uuid>,
    pub label: String,
}

/// A file of the book, named by its hash.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResourceRef {
    pub hash: String,
    pub id: String,
    pub media_type: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SourceRef {
    pub anchor: Option<String>,
    pub entry: Uuid,
    pub fragment: Option<String>,
    pub note: Option<String>,
    pub path: String,
}

impl FolderRecord {
    pub fn new(id: Uuid, name: String, icon: String, kind: FolderKind, sort_position: i64, now: Time) -> Self {
        Self {
            id,
            name,
            icon,
            kind,
            created_at: now,
            updated_at: now,
            version: 0,
            observed_version: 0,
            sort_position,
            parent_id: None,
            moved_at: None,
            cover_file: None,
            cover_hash: None,
            awaited_cover_hash: None,
            continuous_playback: Json(Dated::new(true)),
            credits: Json(vec![]),
            language: None,
            description: None,
            last_entry: Json(Dated::default()),
            last_activity_at: now,
            reading_place: None,
            speech: None,
            book_data_hash: None,
        }
    }

    pub fn is_imported_book(&self) -> bool {
        self.book_data_hash.is_some()
    }

    pub fn mark_updated(&mut self, now: Time) {
        self.version = self.version.max(self.observed_version) + 1;
        self.updated_at = now;
    }

    pub fn note_activity(&mut self, now: Time) {
        self.last_activity_at = self.last_activity_at.max(now);
    }

    /// A move has a date of its own and is no change of the version: a move and an edit made on two devices both stay.
    pub fn move_into(&mut self, parent: Option<Uuid>, now: Time) {
        self.parent_id = parent;
        self.moved_at = Some(Time::after(now, self.moved_at));
        // Deleted elsewhere, it waits here because a screen shows it: a move keeps it, as an edit does.
        if self.observed_version > self.version {
            self.mark_updated(now);
        }
    }
}

impl EntryRecord {
    pub fn mark_updated(&mut self, now: Time) {
        self.version = self.version.max(self.observed_version) + 1;
        self.updated_at = now;
    }

    /// The title or the text changed, alone or with the audio.
    pub fn mark_text_updated(&mut self, now: Time) {
        self.text_version += 1;
        self.text_updated_at = Some(Time::after(now, self.text_updated_at));
        self.mark_updated(now);
    }

    /// As `FolderRecord::move_into`.
    pub fn move_into(&mut self, folder: Uuid, position: i64, now: Time) {
        self.folder_id = folder;
        self.moved_at = Some(Time::after(now, self.moved_at));
        self.sort_order = Json(SortOrder { position, at: None, id: Some(Uuid::new_v4()) });
        if self.observed_version > self.version {
            self.mark_updated(now);
        }
    }

    /// The order of every list and of playback. Two devices can give equal positions.
    pub fn sort_key(&self) -> (i64, Time, Uuid) {
        (self.sort_order.position, self.created_at, self.id)
    }
}

impl NoteRecord {
    pub fn mark_updated(&mut self, now: Time) {
        self.version = self.version.max(self.observed_version) + 1;
        self.updated_at = now;
    }
}

impl BookData {
    pub fn hash(&self) -> Result<String> {
        let json = serde_json::to_vec(self).map_err(|e| rusqlite::Error::ToSqlConversionFailure(e.into()))?;
        Ok(koro_book::sha256_hex(&json))
    }
}
