//! One chapter as a tree.

use std::collections::{BTreeMap, HashMap, HashSet};

/// Identifies a place inside a chapter that other nodes can point to. Unique within one chapter, across the main flow
/// and every detached note.
pub type AnchorId = String;

/// One chapter as a versioned tree: containers own blocks, text blocks own inline content, text runs carry marks. Child
/// order is reading order.
///
/// The document keeps no offsets and no generated list labels. `TextProjection` derives both.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct ChapterDocument {
    /// The default language of the chapter. Blocks and runs inherit it from the nearest ancestor that sets one.
    pub language: Option<String>,
    /// The main flow.
    pub blocks: Vec<Block>,
    /// Detached notes by note ID. A note is stored once however many references point to it.
    pub notes: BTreeMap<String, Vec<Block>>,
}

/// Independent traits of a run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Marks {
    pub emphasis: bool,
    pub strong: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Block {
    pub anchor: Option<AnchorId>,
    pub language: Option<String>,
    pub content: Content,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Content {
    /// A text block. `level` is 1 through 6.
    Heading { level: u8, inlines: Vec<Inline> },
    /// A text block.
    Paragraph { inlines: Vec<Inline> },
    /// A container.
    Quotation { blocks: Vec<Block> },
    /// A container. It stores its kind and start number, never generated labels.
    List(List),
    /// A non-text object. Its alternative description is not projected.
    Image(Image),
    /// A semantic boundary without printable text.
    SceneBreak,
}

/// How an ordered list numbers its items. Unordered lists ignore it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ListStyle {
    #[default]
    Decimal,
    LowerAlpha,
    UpperAlpha,
    LowerRoman,
    UpperRoman,
}

#[derive(Debug, Clone, PartialEq)]
pub struct List {
    pub ordered: bool,
    /// The number of the first item of an ordered list. `None` means 1.
    pub start: Option<i64>,
    /// A number a style cannot show, such as 0 in roman, falls back to decimal.
    pub style: ListStyle,
    pub items: Vec<ListItem>,
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct ListItem {
    pub anchor: Option<AnchorId>,
    pub language: Option<String>,
    pub blocks: Vec<Block>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Image {
    /// The book's own resource ID. Paths of a device never appear in a document.
    pub resource: String,
    pub alt: Option<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Inline {
    Text(TextRun),
    Link(Link),
    NoteRef(NoteRef),
    /// Emits one LF.
    HardBreak,
    /// A target inside a text block, such as a note or contents entry that points into a paragraph. It has no text.
    Anchor(AnchorId),
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct TextRun {
    /// Literal text. The projection never trims, collapses or normalizes it.
    pub text: String,
    pub language: Option<String>,
    pub marks: Marks,
}

/// A link over text runs. Its children are runs only, so links cannot nest.
#[derive(Debug, Clone, PartialEq)]
pub struct Link {
    pub target: LinkTarget,
    pub runs: Vec<TextRun>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LinkTarget {
    External {
        url: String,
    },
    /// An anchor in the same chapter.
    Anchor(AnchorId),
    /// Another chapter. Without an anchor, its start.
    Entry {
        entry: String,
        anchor: Option<AnchorId>,
    },
}

#[derive(Debug, Clone, PartialEq)]
pub struct NoteRef {
    /// The visible label, emitted once into the text.
    pub label: String,
    pub target: NoteTarget,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NoteTarget {
    /// A detached note of this chapter, by note ID.
    Local(String),
    /// A block of another chapter's main flow.
    Qualified { entry: String, anchor: AnchorId },
}

impl From<Content> for Block {
    fn from(content: Content) -> Self {
        Self { anchor: None, language: None, content }
    }
}

/// The target of a link or of a note reference.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Target<'a> {
    Link(&'a LinkTarget),
    Note(&'a NoteTarget),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DocumentIssue {
    /// Two nodes of the chapter, in any scope, share an anchor. The projection keeps the first in reading order.
    DuplicateAnchor(AnchorId),
    /// A note reference points to a note the document does not store.
    MissingNote(String),
    InvalidHeadingLevel(u8),
    /// An anchor or note ID outside ASCII. Languages differ in when two such strings are equal. The importer issues short
    /// ASCII IDs and keeps source fragments in source references.
    NonAsciiIdentifier(String),
}

impl ChapterDocument {
    pub fn new(blocks: Vec<Block>) -> Self {
        Self { blocks, ..Self::default() }
    }

    /// Structural problems the types cannot rule out. Reading order: main flow, then notes by ID. A chapter with issues
    /// still projects and opens.
    pub fn issues(&self) -> Vec<DocumentIssue> {
        let mut check = IssueCheck { document: self, issues: vec![], seen: HashMap::new(), foreign: HashSet::new() };
        check.blocks(&self.blocks);
        for (id, note) in &self.notes {
            if !id.is_ascii() {
                check.issues.push(DocumentIssue::NonAsciiIdentifier(id.clone()));
            }
            check.blocks(note);
        }
        check.issues
    }

    /// Every target of a link or note reference: main flow, then notes by ID.
    pub fn targets(&self) -> Vec<Target<'_>> {
        let mut result = vec![];
        collect_targets(&self.blocks, &mut result);
        for note in self.notes.values() {
            collect_targets(note, &mut result);
        }
        result
    }

    /// Replaces every chapter ID in a link or note reference by `map[id]`. An ID the map lacks stays as it is. The
    /// library turns the importer's temporary chapter IDs into its own with it.
    pub fn replace_chapter_ids(&mut self, map: &HashMap<String, String>) {
        self.for_each_inlines_mut(&mut |inlines| {
            for inline in inlines {
                let entry = match inline {
                    Inline::Link(Link { target: LinkTarget::Entry { entry, .. }, .. }) => entry,
                    Inline::NoteRef(NoteRef { target: NoteTarget::Qualified { entry, .. }, .. }) => entry,
                    _ => continue,
                };
                if let Some(new) = map.get(entry) {
                    entry.clone_from(new);
                }
            }
        });
    }

    /// The note reference at a main-flow inline path of the projection, if the path leads to one.
    pub fn note_ref_at(&self, path: &[u32]) -> Option<&NoteRef> {
        match self.inline_at(path)? {
            Inline::NoteRef(note) => Some(note),
            _ => None,
        }
    }

    /// The inline at a main-flow path of the projection. That of a run of a link is no inline.
    pub fn inline_at(&self, path: &[u32]) -> Option<&Inline> {
        fn find<'a>(blocks: &'a [Block], path: &[u32]) -> Option<&'a Inline> {
            let (&first, rest) = path.split_first()?;
            match &blocks.get(first as usize)?.content {
                Content::Heading { inlines, .. } | Content::Paragraph { inlines } => {
                    let &[index] = rest else { return None };
                    inlines.get(index as usize)
                }
                Content::Quotation { blocks } => find(blocks, rest),
                Content::List(list) => {
                    let (&item, rest) = rest.split_first()?;
                    find(&list.items.get(item as usize)?.blocks, rest)
                }
                Content::Image(_) | Content::SceneBreak => None,
            }
        }
        find(&self.blocks, path)
    }

    /// Hands over the inlines of every text block, notes included, to be changed.
    pub(crate) fn for_each_inlines_mut(&mut self, body: &mut impl FnMut(&mut Vec<Inline>)) {
        fn visit(blocks: &mut [Block], body: &mut impl FnMut(&mut Vec<Inline>)) {
            for block in blocks {
                match &mut block.content {
                    Content::Heading { inlines, .. } | Content::Paragraph { inlines } => body(inlines),
                    Content::Quotation { blocks } => visit(blocks, body),
                    Content::List(list) => list.items.iter_mut().for_each(|item| visit(&mut item.blocks, body)),
                    Content::Image(_) | Content::SceneBreak => {}
                }
            }
        }
        visit(&mut self.blocks, body);
        self.notes.values_mut().for_each(|note| visit(note, body));
    }
}

/// Every anchor of `blocks` in reading order: of blocks, list items and inline ones.
pub(crate) fn for_each_anchor<'a>(blocks: &'a [Block], body: &mut impl FnMut(&'a AnchorId)) {
    for block in blocks {
        block.anchor.iter().for_each(&mut *body);
        match &block.content {
            Content::Heading { inlines, .. } | Content::Paragraph { inlines } => {
                for inline in inlines {
                    if let Inline::Anchor(id) = inline {
                        body(id);
                    }
                }
            }
            Content::Quotation { blocks } => for_each_anchor(blocks, body),
            Content::List(list) => {
                for item in &list.items {
                    item.anchor.iter().for_each(&mut *body);
                    for_each_anchor(&item.blocks, body);
                }
            }
            Content::Image(_) | Content::SceneBreak => {}
        }
    }
}

pub(crate) fn collect_targets<'a>(blocks: &'a [Block], result: &mut Vec<Target<'a>>) {
    for block in blocks {
        match &block.content {
            Content::Heading { inlines, .. } | Content::Paragraph { inlines } => {
                result.extend(inlines.iter().filter_map(|inline| match inline {
                    Inline::Link(link) => Some(Target::Link(&link.target)),
                    Inline::NoteRef(note) => Some(Target::Note(&note.target)),
                    _ => None,
                }));
            }
            Content::Quotation { blocks } => collect_targets(blocks, result),
            Content::List(list) => list.items.iter().for_each(|item| collect_targets(&item.blocks, result)),
            Content::Image(_) | Content::SceneBreak => {}
        }
    }
}

struct IssueCheck<'a> {
    document: &'a ChapterDocument,
    issues: Vec<DocumentIssue>,
    /// How often each anchor was met.
    seen: HashMap<&'a str, usize>,
    foreign: HashSet<&'a str>,
}

impl<'a> IssueCheck<'a> {
    fn blocks(&mut self, blocks: &'a [Block]) {
        for block in blocks {
            self.anchor(block.anchor.as_ref());
            match &block.content {
                Content::Heading { level, inlines } => {
                    if !(1..=6).contains(level) {
                        self.issues.push(DocumentIssue::InvalidHeadingLevel(*level));
                    }
                    self.inlines(inlines);
                }
                Content::Paragraph { inlines } => self.inlines(inlines),
                Content::Quotation { blocks } => self.blocks(blocks),
                Content::List(list) => {
                    for item in &list.items {
                        self.anchor(item.anchor.as_ref());
                        self.blocks(&item.blocks);
                    }
                }
                Content::Image(_) | Content::SceneBreak => {}
            }
        }
    }

    fn inlines(&mut self, inlines: &'a [Inline]) {
        for inline in inlines {
            match inline {
                Inline::NoteRef(NoteRef { target: NoteTarget::Local(id), .. })
                    if !self.document.notes.contains_key(id) =>
                {
                    self.issues.push(DocumentIssue::MissingNote(id.clone()));
                }
                Inline::Anchor(id) => self.anchor(Some(id)),
                _ => {}
            }
        }
    }

    fn anchor(&mut self, anchor: Option<&'a AnchorId>) {
        let Some(anchor) = anchor else { return };
        if !anchor.is_ascii() && self.foreign.insert(anchor) {
            self.issues.push(DocumentIssue::NonAsciiIdentifier(anchor.clone()));
        }
        let count = self.seen.entry(anchor).or_default();
        *count += 1;
        if *count == 2 {
            self.issues.push(DocumentIssue::DuplicateAnchor(anchor.clone()));
        }
    }
}
