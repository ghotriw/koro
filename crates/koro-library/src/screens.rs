//! What a screen shows, each read whole at one moment. Read piece by piece, a change made in between, such as one that a sync
//! brings, would give a place of one text and the words of another.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::PoisonError;

use koro_book::TextIdentity;
use rusqlite::Connection;
use uuid::Uuid;

use crate::commands::{entries_of, entry, folder, offset_now};
use crate::error::{Error, Result};
use crate::library::{Entry, Folder, Library, Note, ReadingPlace, reading_place};
use crate::reading::{ReadingText, Source, book_text};
use crate::records::*;
use crate::store::Record;

/// Where a text opens.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OpeningPlace {
    /// Where the user left it.
    Saved,
    /// The start of a chapter, or the section in it that an item of the contents names. An anchor the chapter does not have,
    /// and any in one that cannot be read, is its start.
    Chapter { entry: Uuid, anchor: Option<String> },
}

/// A text as it is opened: a whole book, or one entry.
#[derive(Debug, Clone, PartialEq)]
pub struct OpenText {
    pub title: String,
    /// The book it is, or is a part of, also as a chapter that is read on its own.
    pub book: Option<Uuid>,
    /// None for a whole book.
    pub entry: Option<Entry>,
    pub text: ReadingText,
    /// None is the start of the text.
    pub place: Option<ReadingPlace>,
    /// The images by the names the text has for them. One whose file is not here is left out.
    pub images: HashMap<String, PathBuf>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct BookPage {
    pub folder: Folder,
    /// All of them, also those outside the flow of the book. Each once: many rows can lead into one.
    pub chapters: Vec<Entry>,
    /// The contents, or the chapters of a book without any.
    pub rows: Vec<BookRow>,
    /// The share of the text before the reading place, 0 to 1.
    pub progress: f64,
    /// The chapter the book opens in, by its place in `chapters`.
    pub resumed: Option<u32>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct BookRow {
    /// It can be empty, and labels repeat.
    pub label: String,
    /// The chapter it leads to, by its place in `BookPage::chapters`; none for the title of a group.
    pub chapter: Option<u32>,
    /// The section in the chapter it leads to; none for its start.
    pub anchor: Option<String>,
    pub depth: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NotesScope {
    Entry(Uuid),
    /// Those of a book are under its chapters, in reading order: a note is kept with its chapter, but to the user it is one
    /// of the book.
    Book(Uuid),
    /// The book or the entry the user made a note in last comes first.
    All,
}

/// The notes of one entry, in the order of its text; those without a place come last.
#[derive(Debug, Clone, PartialEq)]
pub struct NoteSection {
    pub id: Uuid,
    /// None when the entry is not here: a note from another device can come before it.
    pub entry: Option<Entry>,
    /// The name of the book it is a chapter of.
    pub book: Option<String>,
    pub notes: Vec<Note>,
}

// A text.
impl Library {
    /// The primary chapters of a book as one text. A chapter that cannot be read has a block that says so.
    pub fn open_book(&self, id: Uuid, place: OpeningPlace) -> Result<OpenText> {
        let (title, saved, sources, images) = self.read(|store| {
            let record = folder(store, id)?;
            let chapters = entries_of(store, id)?.into_iter().filter(|entry| entry.is_primary);
            let sources = chapters.map(|entry| Source::read(store, entry)).collect::<Result<Vec<_>>>()?;
            Ok((record.name.clone(), reading_place(store, &record)?, sources, self.images(store, id)?))
        })?;
        let place = opening(place, saved, &sources);
        Ok(OpenText { title, book: Some(id), entry: None, text: book_text(sources), place, images })
    }

    /// One entry, such as an auxiliary chapter or an entry of a collection.
    pub fn open_entry(&self, id: Uuid, place: OpeningPlace) -> Result<OpenText> {
        let (mut open, source) = self.read(|store| self.source_of(store, id))?;
        let sources = [source];
        open.place = opening(place, open.place, &sources);
        let [source] = sources;
        Ok(OpenText { text: source.text(), ..open })
    }

    /// The entry again, after a change, for a reader that shows it at `offset` in the text with identity `made_in`. It opens
    /// where that place is now.
    pub fn reopen_entry(&self, id: Uuid, offset: u32, made_in: &TextIdentity) -> Result<OpenText> {
        let (open, source) = {
            // Held while the entry is read: a new text and its edit are seen together.
            let edits = self.edits.lock().unwrap_or_else(PoisonError::into_inner);
            let (mut open, source) = self.read(|store| self.source_of(store, id))?;
            let offset = offset_now(&source.record, offset, made_in, &edits);
            open.place = offset.map(|offset| ReadingPlace { entry: id, offset });
            (open, source)
        };
        Ok(OpenText { text: source.text(), ..open })
    }

    /// The entry without its text, at its saved place, and the source of the text.
    fn source_of(&self, store: &Connection, id: Uuid) -> Result<(OpenText, Source)> {
        let record = entry(store, id)?;
        let folder = folder(store, record.folder_id)?;
        let shown = self.show_entry(record.clone(), folder.kind);
        let open = OpenText {
            title: shown.title.clone(),
            book: (folder.kind == FolderKind::Book).then_some(folder.id),
            place: shown.place.map(|offset| ReadingPlace { entry: id, offset }),
            entry: Some(shown),
            text: ReadingText::default(),
            images: self.images(store, folder.id)?,
        };
        Ok((open, Source::read(store, record)?))
    }

    fn images(&self, store: &Connection, folder: Uuid) -> Result<HashMap<String, PathBuf>> {
        let Some(book) = BookRecord::find(store, folder)? else { return Ok(HashMap::new()) };
        let directory = self.files.book(folder);
        let files = book.data.0.resources.into_iter().map(|resource| (resource.id, directory.join(resource.hash)));
        Ok(files.filter(|(_, path)| path.exists()).collect())
    }
}

fn opening(place: OpeningPlace, saved: Option<ReadingPlace>, sources: &[Source]) -> Option<ReadingPlace> {
    let OpeningPlace::Chapter { entry, anchor } = place else { return saved };
    let source = sources.iter().find(|source| source.record.id == entry);
    let offset = anchor.and_then(|anchor| source?.document()?.projection().anchors().get(&anchor).copied());
    Some(ReadingPlace { entry, offset: offset.unwrap_or(0) })
}

// The screen of a book.
impl Library {
    pub fn book(&self, id: Uuid) -> Result<BookPage> {
        self.read(|store| {
            let folder =
                self.folders_in(store)?.into_iter().find(|folder| folder.id == id).ok_or(Error::FolderDeleted)?;
            let chapters: Vec<_> =
                entries_of(store, id)?.into_iter().map(|record| self.show_entry(record, folder.kind)).collect();
            let numbers = (0..).zip(&chapters).map(|(number, chapter)| (chapter.id, number)).collect();
            let contents = BookRecord::find(store, id)?.map(|book| book.data.0.contents).unwrap_or_default();
            let mut rows = vec![];
            add_rows(contents, &numbers, 0, &mut rows);
            if rows.is_empty() {
                let row = |(number, chapter): (u32, &Entry)| BookRow {
                    label: chapter.title.clone(),
                    chapter: Some(number),
                    anchor: None,
                    depth: 0,
                };
                rows = (0..).zip(&chapters).map(row).collect();
            }
            let place = folder.reading_place;
            let first = || (0..).zip(&chapters).find(|(_, chapter)| chapter.is_primary).map(|(number, _)| number);
            let resumed = place.and_then(|place| numbers.get(&place.entry).copied()).or_else(first);
            Ok(BookPage { progress: progress(place, &chapters), folder, chapters, rows, resumed })
        })
    }
}

/// An item that leads nowhere stays only above items that lead somewhere.
fn add_rows(items: Vec<ContentsItem>, numbers: &HashMap<Uuid, u32>, depth: u32, rows: &mut Vec<BookRow>) {
    for item in items {
        let chapter = item.entry.and_then(|id| numbers.get(&id).copied());
        let index = rows.len();
        rows.push(BookRow { label: item.label, chapter, anchor: item.anchor, depth });
        add_rows(item.children, numbers, depth + 1, rows);
        // What is left below it leads somewhere.
        if chapter.is_none() && rows.len() == index + 1 {
            rows.pop();
        }
    }
}

fn progress(place: Option<ReadingPlace>, chapters: &[Entry]) -> f64 {
    let (mut before, mut total) = (0, 0);
    for chapter in chapters.iter().filter(|chapter| chapter.is_primary) {
        if let Some(place) = place.filter(|place| place.entry == chapter.id) {
            before = total + u64::from(place.offset.min(chapter.text_length));
        }
        total += u64::from(chapter.text_length);
    }
    if total == 0 { 0.0 } else { before as f64 / total as f64 }
}

// Notes.
impl Library {
    /// Only entries that have notes. One that was deleted has none.
    pub fn notes(&self, scope: NotesScope) -> Result<Vec<NoteSection>> {
        self.read(|store| {
            let notes = match scope {
                NotesScope::Entry(id) => self.show_notes(store, "WHERE entry_id = ?", [id])?,
                NotesScope::Book(id) => {
                    let condition = "WHERE entry_id IN (SELECT id FROM entries WHERE folder_id = ?)";
                    self.show_notes(store, condition, [id])?
                }
                NotesScope::All => self.show_notes(store, "", [])?,
            };
            let mut by_entry: HashMap<Uuid, Vec<Note>> = HashMap::new();
            for note in notes {
                by_entry.entry(note.entry).or_default().push(note);
            }
            // What is shown together: a book, or one entry.
            let mut wholes: Vec<Vec<NoteSection>> = vec![];
            while let Some(&id) = by_entry.keys().next() {
                let record = EntryRecord::find(store, id)?;
                let folder = record.as_ref().map(|record| folder(store, record.folder_id)).transpose()?;
                let mut section = |id: Uuid, record: Option<EntryRecord>, folder: Option<&FolderRecord>| {
                    let notes = by_entry.remove(&id)?;
                    let entry = record.zip(folder).map(|(record, folder)| self.show_entry(record, folder.kind));
                    let book = folder.filter(|folder| folder.kind == FolderKind::Book).map(|book| book.name.clone());
                    Some(NoteSection { id, entry, book, notes })
                };
                wholes.push(match &folder {
                    Some(book) if book.kind == FolderKind::Book => entries_of(store, book.id)?
                        .into_iter()
                        .filter_map(|chapter| section(chapter.id, Some(chapter), Some(book)))
                        .collect(),
                    _ => section(id, record, folder.as_ref()).into_iter().collect(),
                });
            }
            wholes.sort_by_key(|sections| {
                let notes = sections.iter().flat_map(|section| &section.notes);
                std::cmp::Reverse(notes.map(|note| (note.created_at, note.id)).max())
            });
            Ok(wholes.into_iter().flatten().collect())
        })
    }
}
