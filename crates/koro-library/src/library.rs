//! The library as the app sees it: opening it, and what it shows. All values are copies; after a change the app asks
//! again.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};

use koro_book::{ChapterDocument, Inline, InlineKind, LinkTarget, NoteTarget, TextEdit, TextIdentity, TextProjection};
use rusqlite::Connection;
use uuid::Uuid;

use crate::audio::{AudioOrigin, AudioSource, document};
use crate::change::Observer;
use crate::commands::{entries_of, entry, folder};
use crate::error::{Error, Result};
use crate::files::{Files, remove_all};
use crate::hierarchy::{Contents, Hierarchy};
use crate::lock::Lock;
use crate::records::*;
use crate::store::{self, Record};
use crate::time::Time;
use crate::timings::WordTiming;

/// The library in one folder on the disk. It can be used from any thread: changes wait for each other, reading does not
/// wait for them.
pub struct Library {
    pub(crate) writer: Mutex<Connection>,
    reader: Mutex<Connection>,
    pub(crate) files: Files,
    pub(crate) observer: Mutex<Option<Arc<dyn Observer>>>,
    /// The last edit of each text since the library was opened, to carry the place of an open reader over it.
    pub(crate) edits: Mutex<HashMap<Uuid, TextEdit>>,
    /// The last field: it is given back once the store is closed.
    _lock: Lock,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Folder {
    pub id: Uuid,
    /// The folder it is shown in; none at the top.
    pub parent: Option<Uuid>,
    pub name: String,
    pub icon: String,
    pub kind: FolderKind,
    /// Its chapters stay as they are: none is added, removed, moved or edited.
    pub is_imported_book: bool,
    pub created_at: Time,
    pub cover: Option<PathBuf>,
    pub continuous_playback: bool,
    pub credits: Vec<Credit>,
    pub language: Option<String>,
    pub description: Option<String>,
    /// At any depth.
    pub contents: Contents,
    /// Stands for exactly what is in it, for `delete_folder`.
    pub members: u64,
    /// The entries, folders and books directly in it.
    pub item_count: u32,
    /// Of everything in it.
    pub last_activity_at: Time,
    /// The entry to resume in a collection.
    pub last_entry: Option<Uuid>,
    /// Where a book is resumed.
    pub reading_place: Option<ReadingPlace>,
    pub speech: Option<Speech>,
}

/// A chapter and an offset in its text.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ReadingPlace {
    pub entry: Uuid,
    pub offset: u32,
}

/// Where a link or a note reference leads.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TextTarget {
    Url(String),
    Place(ReadingPlace),
    /// The text of a note, and the label it is referred to by.
    Note {
        label: String,
        text: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AudioState {
    None,
    Here(PathBuf),
    /// Another device has it.
    Missing,
    /// The user freed its space.
    Freed,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Entry {
    pub id: Uuid,
    pub folder: Uuid,
    pub title: String,
    pub kind: ContentKind,
    /// False for a chapter outside the flow of its book.
    pub is_primary: bool,
    pub created_at: Time,
    pub finished_at: Option<Time>,
    /// Of the source of the text: another one with the same `text` is another formatting.
    pub source_hash: String,
    pub text: TextIdentity,
    pub text_length: u32,
    /// Where it opens.
    pub place: Option<u32>,
    pub audio: AudioState,
    /// Names the audio, for `save_listened`.
    pub audio_hash: Option<String>,
    pub audio_origin: Option<AudioOrigin>,
    pub audio_size: Option<u64>,
    pub audio_source: AudioSource,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Note {
    pub id: Uuid,
    pub entry: Uuid,
    pub quote: String,
    pub comment: String,
    /// Start and end in the text the entry has now; none when the quote is no longer in it.
    pub range: Option<(u32, u32)>,
    pub created_at: Time,
    pub updated_at: Time,
}

// Opening.
impl Library {
    /// Opens the library in `root`, or makes one there. A store that cannot be read or has another format is an error and
    /// is left as it is. One that is open already is `InUse`, here and in another process.
    pub fn open(root: &Path) -> Result<Self> {
        fs::create_dir_all(root)?;
        Self::open_locked(root, Lock::take(root)?)
    }

    fn open_locked(root: &Path, lock: Lock) -> Result<Self> {
        let writer = store::open(root)?;
        let files = Files::open(root, &writer)?;
        files.remove_unnamed(&writer)?;
        Ok(Self {
            writer: Mutex::new(writer),
            reader: Mutex::new(store::open_reader(root)?),
            files,
            observer: Mutex::default(),
            edits: Mutex::default(),
            _lock: lock,
        })
    }

    /// Deletes the library in `root` with its files and opens an empty one. Only after the user agreed, never because of
    /// an error alone.
    pub fn start_over(root: &Path) -> Result<Self> {
        fs::create_dir_all(root)?;
        let lock = Lock::take(root)?;
        remove_all(root)?;
        Self::open_locked(root, lock)
    }

    pub fn set_observer(&self, observer: Option<Arc<dyn Observer>>) {
        *self.observer.lock().unwrap_or_else(PoisonError::into_inner) = observer;
    }

    /// Reads the library as it is at one moment.
    pub(crate) fn read<T>(&self, work: impl FnOnce(&Connection) -> Result<T>) -> Result<T> {
        let mut store = self.reader.lock().unwrap_or_else(PoisonError::into_inner);
        work(&*store.transaction()?)
    }
}

/// The entries directly in each folder that has any, in no order.
pub(crate) fn entries_by_folder(store: &Connection) -> Result<HashMap<Uuid, Vec<Uuid>>> {
    let mut query = store.prepare_cached("SELECT folder_id, id FROM entries")?;
    let mut entries: HashMap<Uuid, Vec<Uuid>> = HashMap::new();
    for row in query.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))? {
        let (folder, entry) = row?;
        entries.entry(folder).or_default().push(entry);
    }
    Ok(entries)
}

// Folders and entries.
impl Library {
    /// Every folder, each before what is in it. Those in one folder are in the order they are shown: what was read,
    /// listened to or added last comes first.
    pub fn folders(&self) -> Result<Vec<Folder>> {
        self.read(|store| {
            let records = FolderRecord::all(store)?;
            let tree = Hierarchy::new(&records);
            let entries = entries_by_folder(store)?;
            let by_id: HashMap<_, _> = records.iter().map(|record| (record.id, record)).collect();
            tree.all().into_iter().map(|id| self.show_folder(store, by_id[&id], &tree, &entries)).collect()
        })
    }

    pub fn folder(&self, id: Uuid) -> Result<Folder> {
        self.folders()?.into_iter().find(|folder| folder.id == id).ok_or(Error::FolderDeleted)
    }

    fn show_folder(
        &self,
        store: &Connection,
        record: &FolderRecord,
        tree: &Hierarchy,
        entries: &HashMap<Uuid, Vec<Uuid>>,
    ) -> Result<Folder> {
        let mut reading_place = None;
        if let Some(stored) = &record.reading_place
            && let Some(chapter) = EntryRecord::find(store, stored.entry)?
            && chapter.folder_id == record.id
            && *chapter.text == stored.place.text
        {
            reading_place = Some(ReadingPlace { entry: chapter.id, offset: stored.place.offset });
        }
        let mut last_entry = None;
        // It may have been moved or deleted since.
        if let Some(id) = record.last_entry.value
            && EntryRecord::find(store, id)?.is_some_and(|entry| entry.folder_id == record.id)
        {
            last_entry = Some(id);
        }
        let own = entries.get(&record.id).map_or(0, |entries| entries.len() as u32);
        Ok(Folder {
            id: record.id,
            parent: tree.parent(record.id),
            name: record.name.clone(),
            icon: record.icon.clone(),
            kind: record.kind,
            is_imported_book: record.is_imported_book(),
            created_at: record.created_at,
            cover: record.cover_file.as_ref().map(|name| self.files.covers.join(name)),
            continuous_playback: record.continuous_playback.value,
            credits: record.credits.0.clone(),
            language: record.language.clone(),
            description: record.description.clone(),
            contents: tree.contents(record.id, entries),
            members: tree.members(record.id, entries),
            item_count: own + tree.children(Some(record.id)).len() as u32,
            last_activity_at: tree.last_activity(record.id),
            last_entry,
            reading_place,
            speech: record.speech.as_ref().map(|speech| speech.value.clone()),
        })
    }

    /// The entries of a folder in their order.
    pub fn entries(&self, folder_id: Uuid) -> Result<Vec<Entry>> {
        self.read(|store| {
            folder(store, folder_id)?;
            Ok(entries_of(store, folder_id)?.into_iter().map(|record| self.show_entry(record)).collect())
        })
    }

    pub fn entry(&self, id: Uuid) -> Result<Entry> {
        self.read(|store| Ok(self.show_entry(entry(store, id)?)))
    }

    fn show_entry(&self, record: EntryRecord) -> Entry {
        Entry {
            place: record.position().place.map(|place| place.offset),
            audio: match (&record.audio, &record.audio_file) {
                (None, _) => AudioState::None,
                (Some(_), Some(name)) => AudioState::Here(self.files.audio.join(name)),
                (Some(_), None) if record.audio_is_freed => AudioState::Freed,
                (Some(_), None) => AudioState::Missing,
            },
            audio_hash: record.audio.as_ref().map(|audio| audio.hash.clone()),
            audio_size: record.audio.as_ref().map(|audio| audio.size),
            audio_origin: record.audio.map(|audio| audio.0.origin),
            audio_source: record.audio_source.value,
            id: record.id,
            folder: record.folder_id,
            title: record.title,
            kind: record.kind,
            is_primary: record.is_primary,
            created_at: record.created_at,
            finished_at: record.finished.value,
            source_hash: record.source_hash,
            text: record.text.0,
            text_length: record.text_length,
        }
    }
}

// Texts.
impl Library {
    /// The document of an entry, of whichever kind.
    pub fn document(&self, id: Uuid) -> Result<ChapterDocument> {
        let (kind, source) = self.read(|store| {
            let record = entry(store, id)?;
            Ok((record.kind, record.source(store)?))
        })?;
        document(kind, &source)
    }

    /// The Markdown of an entry, to be edited.
    pub fn markdown(&self, id: Uuid) -> Result<String> {
        self.read(|store| {
            let record = entry(store, id)?;
            if record.kind != ContentKind::Markdown {
                return Err(Error::ReadOnly);
            }
            String::from_utf8(record.source(store)?).map_err(|_| Error::DamagedText)
        })
    }

    /// The words of the entry's audio; empty without audio.
    pub fn words(&self, id: Uuid) -> Result<Vec<WordTiming>> {
        self.read(|store| entry(store, id)?.words(store))
    }

    /// The contents of an imported book; empty for any other folder.
    pub fn contents(&self, folder: Uuid) -> Result<Vec<ContentsItem>> {
        let book = self.read(|store| BookRecord::find(store, folder))?;
        Ok(book.map(|book| book.data.0.contents).unwrap_or_default())
    }

    /// The images of an imported book by the ID its chapters name them by. One whose file is not here is left out.
    pub fn resources(&self, folder: Uuid) -> Result<HashMap<String, PathBuf>> {
        let Some(book) = self.read(|store| BookRecord::find(store, folder))? else { return Ok(HashMap::new()) };
        let directory = self.files.book(folder);
        let files = book.data.0.resources.into_iter().map(|resource| (resource.id, directory.join(resource.hash)));
        Ok(files.filter(|(_, path)| path.exists()).collect())
    }

    /// Where the link or the note reference at an offset of the entry's text leads; none where there is none, or when what
    /// it names is not here.
    pub fn target_at(&self, id: Uuid, offset: u32) -> Result<Option<TextTarget>> {
        let document = self.document(id)?;
        let text = document.projection();
        let covers = |range: koro_book::Utf16Range| range.location <= offset && offset < range.end();
        let is_target = |kind| matches!(kind, InlineKind::Link | InlineKind::NoteRef);
        let found = text.inlines().iter().find(|inline| is_target(inline.kind) && covers(inline.range));
        let target = match found.and_then(|inline| document.inline_at(&inline.path)) {
            Some(Inline::Link(link)) => match &link.target {
                LinkTarget::External { url } => Some(TextTarget::Url(url.clone())),
                LinkTarget::Anchor(anchor) => {
                    text.anchors().get(anchor).map(|&offset| TextTarget::Place(ReadingPlace { entry: id, offset }))
                }
                LinkTarget::Entry { entry, anchor } => self.other_text(entry)?.map(|(entry, text)| {
                    let offset = anchor.as_ref().and_then(|anchor| text.anchors().get(anchor)).copied().unwrap_or(0);
                    TextTarget::Place(ReadingPlace { entry, offset })
                }),
            },
            Some(Inline::NoteRef(reference)) => {
                let text = match &reference.target {
                    NoteTarget::Local(note) => document.note_projection(note).ok().map(|note| note.text().to_owned()),
                    NoteTarget::Qualified { entry, anchor } => {
                        self.other_text(entry)?.and_then(|(_, text)| block_at(anchor, &text))
                    }
                };
                let label = reference.label.clone();
                text.filter(|text| !text.is_empty()).map(|text| TextTarget::Note { label, text })
            }
            _ => None,
        };
        Ok(target)
    }

    /// Where an anchor is in the text of the entry, such as that of an item of the contents. One the text does not have, and any
    /// in a text that cannot be read, is its start.
    pub fn anchor_offset(&self, id: Uuid, anchor: &str) -> Result<u32> {
        match self.document(id) {
            // The book opens all the same, and says so in place of the chapter.
            Err(Error::MissingText | Error::DamagedText | Error::UnreadableDocument(_)) => Ok(0),
            document => Ok(document?.projection().anchors().get(anchor).copied().unwrap_or(0)),
        }
    }

    /// The text of the entry a document names, when it is here.
    fn other_text(&self, name: &str) -> Result<Option<(Uuid, TextProjection)>> {
        let Ok(id) = Uuid::parse_str(name) else { return Ok(None) };
        match self.document(id) {
            Err(Error::EntryDeleted) => Ok(None),
            document => Ok(Some((id, document?.projection()))),
        }
    }

    /// The share of a book before its reading place, 0 to 1.
    pub fn book_progress(&self, id: Uuid) -> Result<f64> {
        let Some(place) = self.folder(id)?.reading_place else { return Ok(0.0) };
        let chapters = self.read(|store| entries_of(store, id))?;
        let (mut before, mut total) = (0, 0);
        for chapter in chapters.iter().filter(|chapter| chapter.is_primary) {
            if chapter.id == place.entry {
                before = total + u64::from(place.offset.min(chapter.text_length));
            }
            total += u64::from(chapter.text_length);
        }
        Ok(if total == 0 { 0.0 } else { before as f64 / total as f64 })
    }

    // Notes.

    /// The notes of an entry in the order of its text; those without a place come last.
    pub fn notes(&self, entry: Uuid) -> Result<Vec<Note>> {
        self.show_notes("WHERE entry_id = ?", [entry])
    }

    /// The notes of all entries of a folder.
    pub fn folder_notes(&self, folder: Uuid) -> Result<Vec<Note>> {
        self.show_notes("WHERE entry_id IN (SELECT id FROM entries WHERE folder_id = ?)", [folder])
    }

    /// Every note of the library, those of one entry together.
    pub fn all_notes(&self) -> Result<Vec<Note>> {
        self.show_notes("", [])
    }

    fn show_notes(&self, condition: &str, values: impl rusqlite::Params) -> Result<Vec<Note>> {
        self.read(|store| {
            let mut query =
                store.prepare_cached("SELECT id, text FROM entries WHERE id IN (SELECT entry_id FROM notes)")?;
            let texts: HashMap<Uuid, store::Json<TextIdentity>> =
                query.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?.collect::<rusqlite::Result<_>>()?;
            let show = |record: NoteRecord| Note {
                range: record
                    .range
                    .filter(|_| texts.get(&record.entry_id) == Some(&record.text))
                    .map(|range| (range.location, range.location + range.length)),
                id: record.id,
                entry: record.entry_id,
                quote: record.quote,
                comment: record.comment,
                created_at: record.created_at,
                updated_at: record.updated_at,
            };
            let mut notes: Vec<_> = NoteRecord::select(store, condition, values)?.into_iter().map(show).collect();
            notes.sort_by_key(|note| (note.entry, note.range.is_none(), note.range, note.created_at, note.id));
            Ok(notes)
        })
    }
}

/// The text of the block that carries the anchor, or of the one at the anchor's place.
fn block_at(anchor: &str, text: &TextProjection) -> Option<String> {
    use koro_book::BlockKind::{Heading, Paragraph};
    let slice = |range: koro_book::Utf16Range| crate::notes::slice(text.text(), range.into()).map(str::to_owned);
    let own = text.blocks().iter().find(|block| block.anchor.as_deref() == Some(anchor) && block.range.length > 0);
    if let Some(block) = own {
        return slice(block.range);
    }
    let &offset = text.anchors().get(anchor)?;
    let blocks = text.blocks().iter().filter(|block| matches!(block.kind, Heading | Paragraph));
    let here = blocks.into_iter().find(|block| block.range.location <= offset && offset <= block.range.end());
    here.and_then(|block| slice(block.range))
}
