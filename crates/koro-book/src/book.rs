//! A whole book, whatever format it came in.

use std::collections::{HashMap, HashSet};

use crate::document::*;

/// The importer's ID of a chapter or a resource. Temporary: the library puts its own in place when it saves the book.
pub type ChapterId = String;
pub type ResourceId = String;

/// What an importer makes. It has no offsets: text, ranges and anchors come from `TextProjection`.
#[derive(Debug, Clone, PartialEq)]
pub struct BookDocument {
    pub metadata: BookMetadata,
    /// The cover, a resource of the book.
    pub cover: Option<ResourceId>,
    /// The tree of contents. Empty when the source has none; the list of chapters always works.
    pub contents: Vec<ContentsItem>,
    /// In reading order, text outside the contents included.
    pub chapters: Vec<Chapter>,
    /// Images and other files the chapters and the cover refer to, each stored once.
    pub resources: Vec<Resource>,
    /// Where each source path and fragment went.
    pub source_references: Vec<SourceReference>,
    pub source: SourceDescriptor,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BookMetadata {
    pub title: String,
    pub credits: Vec<Credit>,
    /// The default language of the book, as the source declares it (a BCP 47 tag).
    pub language: Option<String>,
    /// What the source says of the book, as plain text: lines, with an empty one between paragraphs.
    pub description: Option<String>,
}

/// A name with a role: `author`, `editor`, `translator`, `illustrator`, `narrator`, `publisher` or `contributor`. A role
/// of the source without a name of its own keeps its code, such as `adp`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Credit {
    pub name: String,
    pub role: String,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Chapter {
    pub id: ChapterId,
    /// The title the contents give the chapter, else its first heading.
    pub title: Option<String>,
    /// `false` for a document the source marks as auxiliary (EPUB `linear="no"`). It keeps its place in the order.
    pub is_primary: bool,
    pub document: ChapterDocument,
}

/// A group has children without a target.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ContentsItem {
    pub label: String,
    pub target: Option<ContentsTarget>,
    pub children: Vec<ContentsItem>,
}

/// A chapter and an anchor in it. Without an anchor, its start.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ContentsTarget {
    pub chapter: ChapterId,
    pub anchor: Option<AnchorId>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Resource {
    pub id: ResourceId,
    pub media_type: String,
    /// SHA-256 of the file's bytes in lowercase hex.
    pub hash: String,
    /// The path in the source archive. The bytes stay there until `BookArchive::write`; a book never holds its images
    /// in memory.
    pub path: String,
}

/// A path of the source and an optional fragment lead to a chapter and an anchor in it, or to a detached note of that
/// chapter. Several fragments can lead to one anchor.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SourceReference {
    pub path: String,
    pub fragment: Option<String>,
    pub chapter: ChapterId,
    /// An anchor in the chapter's main flow. `None` means the start of the chapter.
    pub anchor: Option<AnchorId>,
    /// The detached note the fragment names. Then `anchor` is `None`.
    pub note: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SourceDescriptor {
    /// `epub`.
    pub format: String,
    /// SHA-256 of the source file in lowercase hex.
    pub file_hash: String,
    /// For information: books of an older importer stay valid.
    pub importer_version: u32,
}

/// A structural problem of a whole book that the types cannot rule out.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BookIssue {
    DuplicateChapterId(ChapterId),
    Chapter(ChapterId, DocumentIssue),
    /// A link, note reference or contents target names a chapter the book does not have.
    MissingChapter(ChapterId),
    /// A target names an anchor the chapter's main flow does not have.
    MissingAnchor(ChapterId, AnchorId),
    MissingResource(ResourceId),
}

impl BookDocument {
    /// Structural problems, including links that lead nowhere. A finished import has none. An image whose file the source
    /// lacks is none either: the report lists it and the image keeps its description.
    pub fn issues(&self) -> Vec<BookIssue> {
        let mut issues = vec![];
        let mut anchors: HashMap<&str, HashSet<&str>> = HashMap::new();
        for chapter in &self.chapters {
            let mut own = HashSet::new();
            for_each_anchor(&chapter.document.blocks, &mut |id| {
                own.insert(id.as_str());
            });
            if anchors.insert(&chapter.id, own).is_some() {
                issues.push(BookIssue::DuplicateChapterId(chapter.id.clone()));
            }
        }
        let check = |chapter: &str, anchor: Option<&AnchorId>| match (anchors.get(chapter), anchor) {
            (None, _) => Some(BookIssue::MissingChapter(chapter.into())),
            (Some(known), Some(anchor)) if !known.contains(anchor.as_str()) => {
                Some(BookIssue::MissingAnchor(chapter.into(), anchor.clone()))
            }
            _ => None,
        };

        let mut waiting: Vec<&ContentsItem> = self.contents.iter().rev().collect();
        while let Some(item) = waiting.pop() {
            issues.extend(item.target.as_ref().and_then(|t| check(&t.chapter, t.anchor.as_ref())));
            waiting.extend(item.children.iter().rev());
        }
        if let Some(cover) = &self.cover
            && !self.resources.iter().any(|resource| resource.id == *cover)
        {
            issues.push(BookIssue::MissingResource(cover.clone()));
        }
        for chapter in &self.chapters {
            let own = chapter.document.issues();
            issues.extend(own.into_iter().map(|issue| BookIssue::Chapter(chapter.id.clone(), issue)));
            for target in chapter.document.targets() {
                issues.extend(match target {
                    Target::Link(LinkTarget::Entry { entry, anchor }) => check(entry, anchor.as_ref()),
                    Target::Link(LinkTarget::Anchor(anchor)) => check(&chapter.id, Some(anchor)),
                    Target::Note(NoteTarget::Qualified { entry, anchor }) => check(entry, Some(anchor)),
                    Target::Link(LinkTarget::External { .. }) | Target::Note(NoteTarget::Local(_)) => None,
                });
            }
        }
        issues.extend(self.source_references.iter().filter_map(|r| check(&r.chapter, r.anchor.as_ref())));
        issues
    }
}
