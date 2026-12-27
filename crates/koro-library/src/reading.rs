//! A text as a reader shows it: a whole book in one piece, or one entry. It lives in memory only. What is stored, such as
//! a place or a note, is in the text of its own chapter, and `chapters` leads from one to the other.

use std::collections::HashMap;

use koro_book::{
    Block, ChapterDocument, Content, InlineKind, Marks, NodePath, TextIdentity, TextProjection, Utf16Range, with_stack,
};
use uuid::Uuid;

use crate::audio::document;
use crate::commands::{entries_of, entry, folder};
use crate::error::{Error, Result};
use crate::library::Library;
use crate::records::{ContentKind, EntryRecord, FolderKind};

/// All offsets are in UTF-16 units of `text`.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct ReadingText {
    /// The texts of the chapters with a line break between them, which belongs to neither.
    pub text: String,
    /// In reading order. Together they cover the text but for the line breaks between them.
    pub blocks: Vec<ReadingBlock>,
    /// The parts of the text that look unlike the rest, in reading order.
    pub spans: Vec<ReadingSpan>,
    pub chapters: Vec<ReadingChapter>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ReadingChapter {
    pub entry: Uuid,
    pub title: String,
    pub start: u32,
    pub end: u32,
    /// The first of its blocks.
    pub first_block: u32,
    /// The text its places and notes are made in; none when it cannot be read.
    pub text: Option<TextIdentity>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ReadingBlock {
    pub start: u32,
    pub end: u32,
    pub kind: ReadingBlockKind,
    /// How many quotes and lists it is in.
    pub quotes: u8,
    pub lists: u8,
    pub marker: Marker,
}

#[derive(Debug, Clone, PartialEq)]
pub enum ReadingBlockKind {
    Paragraph,
    /// 1 to 6.
    Heading {
        level: u8,
    },
    /// It has no text. `resource` names one of `Library::resources`.
    Image {
        resource: String,
        description: Option<String>,
    },
    SceneBreak,
    /// In place of a chapter that cannot be read. It has no text.
    Unreadable,
}

/// What the first block of a list item begins with.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Marker {
    None,
    /// It is not in the text.
    Bullet,
    /// The number is in the text, this long.
    Number {
        length: u32,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ReadingSpan {
    pub start: u32,
    pub end: u32,
    pub kind: SpanKind,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SpanKind {
    Strong,
    Emphasis,
    StrongEmphasis,
    Link,
    NoteReference,
}

struct Source {
    record: EntryRecord,
    /// None when the store has no text for the entry.
    source: Option<Vec<u8>>,
}

impl Source {
    /// A store that cannot be read is an error, and no chapter without a text.
    fn read(store: &rusqlite::Connection, record: EntryRecord) -> Result<Self> {
        let source = match record.unchecked_source(store) {
            Err(Error::MissingText) => None,
            source => Some(source?),
        };
        Ok(Self { source, record })
    }

    /// The chapter as a text of its own.
    fn text(self) -> ReadingText {
        let Self { record, source } = self;
        let source = source.and_then(|source| record.checked(source).ok());
        let document = source.and_then(|source| document(record.kind, &source).ok());
        let (mut text, identity) = match document {
            Some(document) => {
                let (text, identity) = of_document(&document);
                (text, Some(identity))
            }
            None => {
                let kind = ReadingBlockKind::Unreadable;
                let block = ReadingBlock { start: 0, end: 0, kind, quotes: 0, lists: 0, marker: Marker::None };
                (ReadingText { blocks: vec![block], ..Default::default() }, None)
            }
        };
        let end = text.text.encode_utf16().count() as u32;
        text.chapters = vec![ReadingChapter {
            entry: record.id,
            title: record.title,
            start: 0,
            end,
            first_block: 0,
            text: identity,
        }];
        text
    }
}

impl Library {
    /// The primary chapters of a book as one text. A chapter that cannot be read has a block that says so.
    pub fn book_text(&self, book: Uuid) -> Result<ReadingText> {
        let sources = self.read(|store| {
            folder(store, book)?;
            let chapters = entries_of(store, book)?.into_iter().filter(|entry| entry.is_primary);
            chapters.map(|entry| Source::read(store, entry)).collect::<Result<Vec<_>>>()
        })?;
        // On one thread: more of them wait for each other's memory. On a Redmi 10C a book of 382 chapters takes 0.11 s so, and
        // 0.5 s on its eight cores. One deep stack for all chapters.
        Ok(with_stack(|| join(sources.into_iter().map(Source::text))))
    }

    /// The text of one entry, such as an auxiliary chapter or an entry of a collection.
    pub fn entry_text(&self, id: Uuid) -> Result<ReadingText> {
        self.read(|store| Source::read(store, entry(store, id)?)).map(Source::text)
    }

    /// Whether the entry is read as a part of its book.
    pub fn reads_in_book(&self, id: Uuid) -> Result<bool> {
        self.read(|store| {
            let entry = entry(store, id)?;
            let is_book = folder(store, entry.folder_id)?.kind == FolderKind::Book;
            Ok(is_book && entry.is_primary && entry.kind == ContentKind::Document)
        })
    }
}

fn join(chapters: impl Iterator<Item = ReadingText>) -> ReadingText {
    let mut book = ReadingText::default();
    let mut offset = 0;
    for (index, chapter) in chapters.enumerate() {
        if index > 0 {
            book.text.push('\n');
            offset += 1;
        }
        let first_block = book.blocks.len() as u32;
        let end = chapter.chapters.last().map_or(0, |chapter| chapter.end);
        book.text += &chapter.text;
        let blocks = chapter.blocks.into_iter();
        book.blocks.extend(blocks.map(|b| ReadingBlock { start: b.start + offset, end: b.end + offset, ..b }));
        let spans = chapter.spans.into_iter();
        book.spans.extend(spans.map(|s| ReadingSpan { start: s.start + offset, end: s.end + offset, ..s }));
        let own = chapter.chapters.into_iter();
        book.chapters.extend(own.map(|c| ReadingChapter { start: offset, end: offset + c.end, first_block, ..c }));
        offset += end;
    }
    book
}

fn of_document(document: &ChapterDocument) -> (ReadingText, TextIdentity) {
    let projection = document.projection();
    let mut walker = Walker { ranges: projection.blocks().iter(), labels: labels(&projection), blocks: vec![] };
    walker.visit(&document.blocks, &mut vec![], (0, 0));
    let spans = projection.inlines().iter().filter_map(|inline| {
        let kind = match (inline.kind, inline.marks) {
            (InlineKind::Link, _) => SpanKind::Link,
            (InlineKind::NoteRef, _) => SpanKind::NoteReference,
            (InlineKind::Text, Marks { emphasis: true, strong: true }) => SpanKind::StrongEmphasis,
            (InlineKind::Text, Marks { strong: true, .. }) => SpanKind::Strong,
            (InlineKind::Text, Marks { emphasis: true, .. }) => SpanKind::Emphasis,
            _ => return None,
        };
        let range = inline.range;
        (range.length > 0).then(|| ReadingSpan { start: range.location, end: range.end(), kind })
    });
    let text =
        ReadingText { spans: spans.collect(), blocks: walker.blocks, text: projection.text().into(), chapters: vec![] };
    (text, projection.identity())
}

/// The length of the number of each list item that shows one.
fn labels(projection: &TextProjection) -> HashMap<&NodePath, u32> {
    let labels = projection.inlines().iter().filter(|inline| inline.kind == InlineKind::ListLabel);
    labels.map(|inline| (&inline.path, inline.range.length)).collect()
}

/// Goes through the document and the blocks of its projection together: both are in reading order, a container before what
/// is in it.
struct Walker<'a> {
    ranges: std::slice::Iter<'a, koro_book::BlockRange>,
    labels: HashMap<&'a NodePath, u32>,
    blocks: Vec<ReadingBlock>,
}

impl Walker<'_> {
    fn next_range(&mut self) -> Utf16Range {
        self.ranges.next().expect("the projection has every block of its document").range
    }

    fn visit(&mut self, blocks: &[Block], path: &mut NodePath, (quotes, lists): (u8, u8)) {
        for (index, block) in blocks.iter().enumerate() {
            path.push(index as u32);
            let range = self.next_range();
            let kind = match &block.content {
                Content::Quotation { blocks } => {
                    self.visit(blocks, path, (quotes.saturating_add(1), lists));
                    path.pop();
                    continue;
                }
                Content::List(list) => {
                    for (index, item) in list.items.iter().enumerate() {
                        self.next_range();
                        path.push(index as u32);
                        let first = self.blocks.len();
                        self.visit(&item.blocks, path, (quotes, lists.saturating_add(1)));
                        let number = self.labels.get(path).copied();
                        let is_text = |block: &&mut ReadingBlock| block.start < block.end;
                        if let Some(block) = self.blocks[first..].iter_mut().find(is_text)
                            && block.marker == Marker::None
                        {
                            block.marker = number.map_or(Marker::Bullet, |length| Marker::Number { length });
                        }
                        path.pop();
                    }
                    path.pop();
                    continue;
                }
                Content::Heading { level, .. } => ReadingBlockKind::Heading { level: *level },
                Content::Paragraph { .. } => ReadingBlockKind::Paragraph,
                Content::Image(image) => {
                    let description = image.alt.as_deref().map(str::trim).filter(|alt| !alt.is_empty());
                    ReadingBlockKind::Image {
                        resource: image.resource.clone(),
                        description: description.map(Into::into),
                    }
                }
                Content::SceneBreak => ReadingBlockKind::SceneBreak,
            };
            path.pop();
            // An empty paragraph shows nothing.
            let is_text = matches!(kind, ReadingBlockKind::Paragraph | ReadingBlockKind::Heading { .. });
            if range.length > 0 || !is_text {
                let (start, end) = (range.location, range.end());
                self.blocks.push(ReadingBlock { start, end, kind, quotes, lists, marker: Marker::None });
            }
        }
    }
}
