//! The library for the apps. The types are those of `koro-library`, declared again as they are there: a field that differs
//! does not compile.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use koro_book::TextIdentity;
use koro_library::{
    AudioOrigin, AudioSource, AudioState, Changes, ContentKind, Contents, ContentsItem, CoverChange, Credit, Entry,
    Folder, FolderKind, FolderProperties, ImportStep, Marker, NewNote, Note, ReadingBlock, ReadingBlockKind,
    ReadingChapter, ReadingPlace, ReadingSpan, ReadingText, SpanKind, Speech, TextChange, TextTarget, Time, Uuid,
    WordTiming,
};

uniffi::custom_type!(Uuid, String, {
    remote,
    lower: |id| id.to_string(),
    try_lift: |text| Ok(Uuid::parse_str(&text)?),
});

uniffi::custom_type!(PathBuf, String, {
    remote,
    lower: |path| path.to_string_lossy().into_owned(),
    try_lift: |text| Ok(text.into()),
});

// Milliseconds since 1970.
uniffi::custom_type!(Time, i64, {
    remote,
    lower: |time| time.0,
    try_lift: |milliseconds| Ok(Time(milliseconds)),
});

#[uniffi::remote(Record)]
pub struct TextIdentity {
    pub version: u32,
    pub hash: String,
}

#[uniffi::remote(Enum)]
pub enum FolderKind {
    Collection,
    Book,
}

#[uniffi::remote(Record)]
pub struct Credit {
    pub name: String,
    pub role: String,
}

#[uniffi::remote(Record)]
pub struct Speech {
    pub voice: String,
    pub speed: f64,
}

/// How much is inside a folder, at any depth. The chapters of a book are not counted.
#[uniffi::remote(Record)]
pub struct Contents {
    pub folders: u32,
    pub books: u32,
    pub entries: u32,
}

#[uniffi::remote(Record)]
pub struct ReadingPlace {
    pub entry: Uuid,
    pub offset: u32,
}

#[uniffi::remote(Record)]
pub struct Folder {
    pub id: Uuid,
    pub parent: Option<Uuid>,
    pub name: String,
    pub icon: String,
    pub kind: FolderKind,
    pub is_imported_book: bool,
    pub created_at: Time,
    pub cover: Option<PathBuf>,
    pub continuous_playback: bool,
    pub credits: Vec<Credit>,
    pub language: Option<String>,
    pub description: Option<String>,
    pub contents: Contents,
    pub members: u64,
    pub item_count: u32,
    pub last_activity_at: Time,
    pub last_entry: Option<Uuid>,
    pub reading_place: Option<ReadingPlace>,
    pub speech: Option<Speech>,
}

#[uniffi::remote(Enum)]
pub enum ContentKind {
    Markdown,
    Document,
}

#[uniffi::remote(Enum)]
pub enum AudioSource {
    Speech,
    File,
}

#[uniffi::remote(Enum)]
pub enum AudioOrigin {
    Generated { voice: String, speed: f64, model_version: String },
    UserFile { name: String },
}

#[uniffi::remote(Enum)]
pub enum TextTarget {
    Url(String),
    Place(ReadingPlace),
    Note { label: String, text: String },
}

#[uniffi::remote(Enum)]
pub enum AudioState {
    None,
    Here(PathBuf),
    Missing,
    Freed,
}

#[uniffi::remote(Record)]
pub struct Entry {
    pub id: Uuid,
    pub folder: Uuid,
    pub title: String,
    pub kind: ContentKind,
    pub is_primary: bool,
    pub created_at: Time,
    pub finished_at: Option<Time>,
    pub source_hash: String,
    pub text: TextIdentity,
    pub text_length: u32,
    pub place: Option<u32>,
    pub audio: AudioState,
    pub audio_hash: Option<String>,
    pub audio_origin: Option<AudioOrigin>,
    pub audio_size: Option<u64>,
    pub audio_source: AudioSource,
}

#[derive(uniffi::Record)]
pub struct TextRange {
    pub start: u32,
    pub end: u32,
}

#[derive(uniffi::Record)]
pub struct EntryNote {
    pub id: Uuid,
    pub entry: Uuid,
    pub quote: String,
    pub comment: String,
    /// In the text the entry has now; none when the quote is no longer in it.
    pub range: Option<TextRange>,
    pub created_at: Time,
}

impl From<Note> for EntryNote {
    fn from(note: Note) -> Self {
        Self {
            id: note.id,
            entry: note.entry,
            quote: note.quote,
            comment: note.comment,
            range: note.range.map(|(start, end)| TextRange { start, end }),
            created_at: note.created_at,
        }
    }
}

#[uniffi::remote(Record)]
pub struct NewNote {
    pub entry: Uuid,
    pub text: TextIdentity,
    pub start_offset: u32,
    pub end_offset: u32,
    pub comment: String,
}

/// `from` is what the user started from.
#[uniffi::remote(Record)]
pub struct TextChange {
    pub from: String,
    pub to: String,
}

#[uniffi::remote(Record)]
pub struct FolderProperties {
    pub name: String,
    pub icon: String,
    pub continuous_playback: bool,
}

#[uniffi::remote(Enum)]
pub enum CoverChange {
    Remove,
    Set(Vec<u8>),
}

#[uniffi::remote(Record)]
pub struct ContentsItem {
    pub anchor: Option<String>,
    pub children: Vec<ContentsItem>,
    pub entry: Option<Uuid>,
    pub label: String,
}

/// A text as a reader shows it: a whole book in one piece, or one entry. All offsets are in UTF-16 units of `text`.
#[uniffi::remote(Record)]
pub struct ReadingText {
    pub text: String,
    pub blocks: Vec<ReadingBlock>,
    pub spans: Vec<ReadingSpan>,
    pub chapters: Vec<ReadingChapter>,
}

#[uniffi::remote(Record)]
pub struct ReadingChapter {
    pub entry: Uuid,
    pub title: String,
    pub start: u32,
    pub end: u32,
    pub first_block: u32,
    pub text: Option<TextIdentity>,
}

#[uniffi::remote(Record)]
pub struct ReadingBlock {
    pub start: u32,
    pub end: u32,
    pub kind: ReadingBlockKind,
    pub quotes: u8,
    pub lists: u8,
    pub marker: Marker,
}

#[uniffi::remote(Enum)]
pub enum ReadingBlockKind {
    Paragraph,
    Heading { level: u8 },
    Image { resource: String, description: Option<String> },
    SceneBreak,
    Unreadable,
}

#[uniffi::remote(Enum)]
pub enum Marker {
    None,
    Bullet,
    Number { length: u32 },
}

#[uniffi::remote(Record)]
pub struct ReadingSpan {
    pub start: u32,
    pub end: u32,
    pub kind: SpanKind,
}

#[uniffi::remote(Enum)]
pub enum SpanKind {
    Strong,
    Emphasis,
    StrongEmphasis,
    Link,
    NoteReference,
}

#[uniffi::remote(Record)]
pub struct WordTiming {
    pub start_offset: u32,
    pub end_offset: u32,
    pub start: f64,
    pub end: f64,
}

/// What a change touched. Ask again for what is shown of it.
#[uniffi::remote(Record)]
pub struct Changes {
    pub folders: HashSet<Uuid>,
    pub entries: HashSet<Uuid>,
    pub places: HashSet<Uuid>,
    pub notes: HashSet<Uuid>,
}

#[uniffi::remote(Enum)]
pub enum ImportStep {
    Copying,
    Reading,
    SavingImages,
    Saving,
}

/// What the app has an answer to. The rest is `Failed`, to be shown. The text of each is its `toString()` in Kotlin and
/// its `description` in Swift: the message of an exception there is another one.
#[derive(Debug, thiserror::Error, uniffi::Error)]
#[uniffi::export(Display)]
pub enum LibraryError {
    #[error("the folder was deleted meanwhile")]
    FolderDeleted,
    #[error("the entry was deleted meanwhile")]
    EntryDeleted,
    #[error("the note was deleted meanwhile")]
    NoteDeleted,
    /// Ask before the other change is replaced.
    #[error("it was changed elsewhere meanwhile")]
    ChangedMeanwhile,
    /// Ask again with what is in the folder now.
    #[error("what is in the folder has just changed, so nothing was deleted")]
    ContentsChanged,
    /// The text on the screen is no longer the one of the entry.
    #[error("the text has changed meanwhile")]
    OtherText,
    /// Ask whether to delete the recording.
    #[error("nothing in the new text matches the recording")]
    RecordingWouldBeLost,
    /// Ask whether to start over.
    #[error("the library was made by another version of Koro")]
    OtherFormat,
    #[error("no space is left on this device")]
    OutOfSpace,
    #[error("cancelled")]
    Cancelled,
    #[error("{reason}")]
    Failed { reason: String },
}

impl From<koro_library::Error> for LibraryError {
    fn from(error: koro_library::Error) -> Self {
        use koro_library::Error;
        match error {
            _ if error.is_cancelled() => Self::Cancelled,
            _ if error.is_out_of_space() => Self::OutOfSpace,
            Error::FolderDeleted => Self::FolderDeleted,
            Error::EntryDeleted => Self::EntryDeleted,
            Error::NoteDeleted => Self::NoteDeleted,
            Error::ChangedMeanwhile => Self::ChangedMeanwhile,
            Error::ContentsChanged => Self::ContentsChanged,
            Error::OtherText => Self::OtherText,
            Error::RecordingWouldBeLost => Self::RecordingWouldBeLost,
            Error::OtherFormat { .. } => Self::OtherFormat,
            other => Self::Failed { reason: other.to_string() },
        }
    }
}

type Result<T> = std::result::Result<T, LibraryError>;

/// Told after a change is stored, on the thread of the call that made it.
#[uniffi::export(with_foreign)]
pub trait LibraryObserver: Send + Sync {
    fn changed(&self, changes: Changes);
}

struct Observer(Arc<dyn LibraryObserver>);

impl koro_library::Observer for Observer {
    fn changed(&self, changes: Changes) {
        self.0.changed(changes);
    }
}

/// Called on the thread of the import.
#[uniffi::export(with_foreign)]
pub trait ImportListener: Send + Sync {
    /// `share` is that of the whole import, 0 to 1. Says whether to go on.
    fn progress(&self, step: ImportStep, share: f64) -> bool;
    /// The cover of the library for this image, a square JPEG; none when the system cannot read it.
    fn cover(&self, image: PathBuf) -> Option<Vec<u8>>;
}

struct Listener(Arc<dyn ImportListener>);

impl koro_library::ImportObserver for Listener {
    fn progress(&self, step: ImportStep, share: f64) -> bool {
        self.0.progress(step, share)
    }
    fn cover(&self, image: &Path) -> Option<Vec<u8>> {
        self.0.cover(image.into())
    }
}

#[derive(uniffi::Record)]
pub struct ImportRequest {
    pub file: PathBuf,
    /// The name the user knows the file by. It names a book without a title.
    pub file_name: Option<String>,
    pub parent: Option<Uuid>,
    pub speech: Option<Speech>,
}

#[derive(uniffi::Record)]
pub struct ImportOutcome {
    pub folder: Uuid,
    pub title: String,
    pub chapter_count: u32,
    /// What of the book is shown more simply or left out, each once with its count.
    pub losses: Vec<String>,
}

/// The library in one folder on the disk. It can be used from any thread: changes wait for each other, reading does not
/// wait for them.
///
/// Not `Library`: the Kotlin bindings use another one of that name.
#[derive(uniffi::Object)]
pub struct KoroLibrary(koro_library::Library);

#[uniffi::export]
impl KoroLibrary {
    /// Opens the library in the folder, or makes one there. One that cannot be opened is left as it is.
    #[uniffi::constructor]
    pub fn open(folder: PathBuf) -> Result<Self> {
        Ok(Self(koro_library::Library::open(&folder)?))
    }

    /// Deletes the library in the folder with its files and opens an empty one. Only after the user agreed.
    #[uniffi::constructor]
    pub fn start_over(folder: PathBuf) -> Result<Self> {
        Ok(Self(koro_library::Library::start_over(&folder)?))
    }

    pub fn set_observer(&self, observer: Option<Arc<dyn LibraryObserver>>) {
        self.0.set_observer(observer.map(|observer| Arc::new(Observer(observer)) as _));
    }

    /// Every folder, each before what is in it. Those in one folder are in the order they are shown.
    pub fn folders(&self) -> Result<Vec<Folder>> {
        Ok(self.0.folders()?)
    }

    pub fn folder(&self, id: Uuid) -> Result<Folder> {
        Ok(self.0.folder(id)?)
    }

    /// The entries of a folder in their order.
    pub fn entries(&self, folder: Uuid) -> Result<Vec<Entry>> {
        Ok(self.0.entries(folder)?)
    }

    pub fn entry(&self, id: Uuid) -> Result<Entry> {
        Ok(self.0.entry(id)?)
    }

    pub fn import_book(&self, request: ImportRequest, listener: Arc<dyn ImportListener>) -> Result<ImportOutcome> {
        let ImportRequest { file, file_name, parent, speech } = request;
        let request = koro_library::ImportRequest { file, file_name, parent, speech };
        let outcome = self.0.import_book(request, &Listener(listener))?;
        let mut losses = BTreeMap::new();
        for issue in outcome.report.of(koro_book::Severity::Loss) {
            *losses.entry(issue.detail.as_str()).or_insert(0) += issue.count;
        }
        let losses =
            losses.into_iter().map(|(what, count)| if count > 1 { format!("{what} ({count})") } else { what.into() });
        Ok(ImportOutcome {
            folder: outcome.folder,
            title: outcome.title,
            chapter_count: outcome.chapter_count as u32,
            losses: losses.collect(),
        })
    }

    // Folders.

    /// The cover is a square JPEG.
    pub fn add_folder(&self, new: FolderProperties, cover: Option<Vec<u8>>, parent: Option<Uuid>) -> Result<Uuid> {
        Ok(self.0.add_folder(new, cover.as_deref(), parent)?)
    }

    /// Changes the properties that differ, and the cover when it is said how. `from` is what the user started from.
    pub fn change_folder(
        &self,
        id: Uuid,
        from: FolderProperties,
        to: FolderProperties,
        cover: Option<CoverChange>,
    ) -> Result<()> {
        Ok(self.0.change_folder(id, from, to, cover)?)
    }

    /// Without a parent it goes to the top.
    pub fn move_folder(&self, id: Uuid, parent: Option<Uuid>) -> Result<()> {
        Ok(self.0.move_folder(id, parent)?)
    }

    /// `agreed` is `Folder.members` as it was when the user was asked.
    pub fn delete_folder(&self, id: Uuid, agreed: u64) -> Result<()> {
        Ok(self.0.delete_folder(id, agreed)?)
    }

    pub fn set_speech(&self, id: Uuid, speech: Speech) -> Result<()> {
        Ok(self.0.set_speech(id, speech)?)
    }

    // Entries.

    pub fn add_entry(&self, folder: Uuid, title: String, markdown: String) -> Result<Uuid> {
        Ok(self.0.add_entry(folder, title, &markdown)?)
    }

    /// Adds a text or Markdown file. `name` is the one the user knows the file by.
    pub fn add_text_file(&self, folder: Uuid, file: PathBuf, name: String) -> Result<Uuid> {
        Ok(self.0.add_text_file(folder, &file, &name)?)
    }

    /// None leaves the title or the text as it is.
    pub fn edit_entry(
        &self,
        id: Uuid,
        title: Option<TextChange>,
        markdown: Option<TextChange>,
        deleting_recording: bool,
    ) -> Result<()> {
        Ok(self.0.edit_entry(id, title, markdown, deleting_recording)?)
    }

    pub fn move_entry(&self, id: Uuid, folder: Uuid) -> Result<()> {
        Ok(self.0.move_entry(id, folder)?)
    }

    pub fn order_entries(&self, folder: Uuid, order: Vec<Uuid>) -> Result<()> {
        Ok(self.0.order_entries(folder, &order)?)
    }

    pub fn set_finished(&self, id: Uuid, is_finished: bool) -> Result<()> {
        Ok(self.0.set_finished(id, is_finished)?)
    }

    pub fn delete_entry(&self, id: Uuid) -> Result<()> {
        Ok(self.0.delete_entry(id)?)
    }

    // Reading.

    /// The primary chapters of a book as one text.
    pub fn book_text(&self, book: Uuid) -> Result<ReadingText> {
        Ok(self.0.book_text(book)?)
    }

    pub fn entry_text(&self, id: Uuid) -> Result<ReadingText> {
        Ok(self.0.entry_text(id)?)
    }

    /// Whether the entry is read as a part of its book.
    pub fn reads_in_book(&self, id: Uuid) -> Result<bool> {
        Ok(self.0.reads_in_book(id)?)
    }

    /// Where the link or the note reference at an offset of the entry's text leads.
    pub fn target_at(&self, id: Uuid, offset: u32) -> Result<Option<TextTarget>> {
        Ok(self.0.target_at(id, offset)?)
    }

    /// Where an anchor of the contents is in the text of its entry.
    pub fn anchor_offset(&self, id: Uuid, anchor: String) -> Result<u32> {
        Ok(self.0.anchor_offset(id, &anchor)?)
    }

    /// The share of a book before its reading place, 0 to 1.
    pub fn book_progress(&self, id: Uuid) -> Result<f64> {
        Ok(self.0.book_progress(id)?)
    }

    /// The source of an entry that can be edited.
    pub fn markdown(&self, id: Uuid) -> Result<String> {
        Ok(self.0.markdown(id)?)
    }

    pub fn contents(&self, book: Uuid) -> Result<Vec<ContentsItem>> {
        Ok(self.0.contents(book)?)
    }

    /// The images of a book by the names its text has for them.
    pub fn resources(&self, book: Uuid) -> Result<HashMap<String, PathBuf>> {
        Ok(self.0.resources(book)?)
    }

    pub fn set_last_entry(&self, id: Uuid) -> Result<()> {
        Ok(self.0.set_last_entry(id)?)
    }

    /// The user read to `offset` in the text of the entry with identity `text`.
    pub fn save_reading_place(&self, id: Uuid, offset: u32, text: TextIdentity) -> Result<()> {
        Ok(self.0.save_reading_place(id, offset, &text)?)
    }

    /// Where a place made in the text with identity `made_in` is now, after an edit.
    pub fn current_offset(&self, id: Uuid, offset: u32, made_in: TextIdentity) -> Result<Option<u32>> {
        Ok(self.0.current_offset(id, offset, &made_in)?)
    }

    pub fn words(&self, id: Uuid) -> Result<Vec<WordTiming>> {
        Ok(self.0.words(id)?)
    }

    // Notes.

    pub fn notes(&self, entry: Uuid) -> Result<Vec<EntryNote>> {
        Ok(self.0.notes(entry)?.into_iter().map(Into::into).collect())
    }

    /// The notes of all entries of a folder, such as the chapters of a book.
    pub fn folder_notes(&self, folder: Uuid) -> Result<Vec<EntryNote>> {
        Ok(self.0.folder_notes(folder)?.into_iter().map(Into::into).collect())
    }

    pub fn all_notes(&self) -> Result<Vec<EntryNote>> {
        Ok(self.0.all_notes()?.into_iter().map(Into::into).collect())
    }

    pub fn add_note(&self, new: NewNote) -> Result<Uuid> {
        Ok(self.0.add_note(new)?)
    }

    pub fn set_comment(&self, id: Uuid, comment: TextChange) -> Result<()> {
        Ok(self.0.set_comment(id, comment)?)
    }

    pub fn delete_note(&self, id: Uuid) -> Result<()> {
        Ok(self.0.delete_note(id)?)
    }
}
