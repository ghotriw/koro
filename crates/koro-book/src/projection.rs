//! The text of a chapter and every range in it.

use std::collections::{BTreeMap, HashMap};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::document::*;
use crate::stack::with_stack;

/// A stored coordinate can be used only where both this version and the hash of the text are the same.
pub const PROJECTION_VERSION: u32 = 1;

/// The main flow or one detached note. Each has its own text and its own coordinates.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum TextScope {
    Main,
    Note(String),
}

/// A half-open range in UTF-16 code units of a scope's text.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub struct Utf16Range {
    pub location: u32,
    pub length: u32,
}

impl Utf16Range {
    pub fn new(location: u32, length: u32) -> Self {
        Self { location, length }
    }

    fn between(start: u32, end: u32) -> Self {
        Self { location: start, length: end - start }
    }

    pub fn end(self) -> u32 {
        self.location + self.length
    }
}

/// Identifies a node inside one scope by child indices from the scope's top-level blocks: a block is `[2]`, the second
/// item of a list at `[2]` is `[2, 1]`, its first block `[2, 1, 0]` and that block's third inline `[2, 1, 0, 2]`. Objects
/// at one offset, such as an image and the paragraph after it, stay distinct.
pub type NodePath = Vec<u32>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BlockKind {
    Heading,
    Paragraph,
    Quotation,
    List,
    ListItem,
    Image,
    SceneBreak,
}

/// Text blocks cover their text, including an ordered list label and hard breaks, but not the separator before them. A
/// container spans its text descendants, or is empty at the current offset without any. An image or scene break is empty
/// at the current offset.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BlockRange {
    pub path: NodePath,
    pub kind: BlockKind,
    pub range: Utf16Range,
    pub anchor: Option<AnchorId>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InlineKind {
    Text,
    Link,
    NoteRef,
    HardBreak,
    /// An empty range at an inline anchor.
    Anchor,
    /// The generated number of an ordered list item, such as `3. `. Its path is the list item's.
    ListLabel,
}

/// A link has a range of its own that spans those of its runs. The label of an ordered list item comes before the inlines
/// of the item's first text block.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InlineRange {
    pub path: NodePath,
    pub kind: InlineKind,
    pub range: Utf16Range,
    /// Of a text run; empty for every other kind.
    pub marks: Marks,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ProjectionError {
    #[error("the chapter has no note {0}")]
    MissingNote(String),
    #[error("a range lies outside the text")]
    RangeOutOfBounds,
    #[error("a range ends inside a character")]
    RangeSplitsScalar,
    /// Two blocks that are not ancestor and descendant share text.
    #[error("two blocks overlap")]
    BlocksOverlap,
    #[error("a block lies outside its container")]
    BlockOutsideContainer,
}

/// The text of one scope with every range in it, made in one pass so they cannot diverge.
///
/// Text blocks are joined with one LF, empty ones included; containers add nothing. Runs are taken literally. An ordered
/// list item puts its number before its first text block, and one without a text block keeps its number to itself.
/// Images and bullets give no text.
#[derive(Debug, Clone, PartialEq)]
pub struct TextProjection {
    scope: TextScope,
    text: String,
    blocks: Vec<BlockRange>,
    inlines: Vec<InlineRange>,
    anchors: BTreeMap<AnchorId, u32>,
    text_hash: String,
}

/// What a stored coordinate is made in: the projection version and the hash of the text.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TextIdentity {
    pub version: u32,
    pub hash: String,
}

impl TextProjection {
    pub fn scope(&self) -> &TextScope {
        &self.scope
    }

    pub fn text(&self) -> &str {
        &self.text
    }

    /// Containers, text blocks and other objects in reading order, a container before its descendants.
    pub fn blocks(&self) -> &[BlockRange] {
        &self.blocks
    }

    /// In reading order, a link before its runs.
    pub fn inlines(&self) -> &[InlineRange] {
        &self.inlines
    }

    /// The start of the block or list item of each anchor, or the place of an inline one. When an anchor repeats, the
    /// first node in reading order owns it.
    pub fn anchors(&self) -> &BTreeMap<AnchorId, u32> {
        &self.anchors
    }

    /// SHA-256 of the text in UTF-8, as lowercase hex.
    pub fn text_hash(&self) -> &str {
        &self.text_hash
    }

    pub fn identity(&self) -> TextIdentity {
        TextIdentity { version: PROJECTION_VERSION, hash: self.text_hash.clone() }
    }

    /// Length of the text in UTF-16 units.
    pub fn length(&self) -> u32 {
        utf16_length(&self.text)
    }

    /// A projection from a text and its ranges, for content that is no document. Checks every range, and that no two
    /// blocks share text unless one contains the other.
    pub fn from_parts(
        scope: TextScope,
        text: String,
        blocks: Vec<BlockRange>,
        inlines: Vec<InlineRange>,
        anchors: BTreeMap<AnchorId, u32>,
    ) -> Result<Self, ProjectionError> {
        let units: Vec<u16> = text.encode_utf16().collect();
        let check = |offset: u32| {
            let offset = offset as usize;
            if offset > units.len() {
                return Err(ProjectionError::RangeOutOfBounds);
            }
            // Valid UTF-16 has a low surrogate only after a high one.
            match units.get(offset) {
                Some(0xDC00..=0xDFFF) => Err(ProjectionError::RangeSplitsScalar),
                _ => Ok(()),
            }
        };
        for range in blocks.iter().map(|b| b.range).chain(inlines.iter().map(|i| i.range)) {
            let end = range.location.checked_add(range.length).ok_or(ProjectionError::RangeOutOfBounds)?;
            check(range.location)?;
            check(end)?;
        }
        anchors.values().try_for_each(|&offset| check(offset))?;
        check_tree(&blocks)?;
        let text_hash = sha256_hex(text.as_bytes());
        Ok(Self { scope, text, blocks, inlines, anchors, text_hash })
    }
}

/// Descendants lie inside their containers; no other two blocks with text overlap.
fn check_tree(blocks: &[BlockRange]) -> Result<(), ProjectionError> {
    let by_path: HashMap<&[u32], Utf16Range> = blocks.iter().map(|b| (b.path.as_slice(), b.range)).collect();
    let mut ordered: Vec<&BlockRange> = blocks.iter().filter(|b| b.range.length > 0).collect();
    for block in &ordered {
        for depth in 0..block.path.len() {
            if let Some(outer) = by_path.get(&block.path[..depth])
                && (outer.location > block.range.location || outer.end() < block.range.end())
            {
                return Err(ProjectionError::BlockOutsideContainer);
            }
        }
    }
    // Whatever starts inside the innermost open range must end inside it and be its descendant.
    ordered.sort_by_key(|b| (b.range.location, std::cmp::Reverse(b.range.end()), b.path.len()));
    let mut open: Vec<&BlockRange> = vec![];
    for block in ordered {
        while open.last().is_some_and(|top| top.range.end() <= block.range.location) {
            open.pop();
        }
        if let Some(top) = open.last() {
            let inside = block.range.end() <= top.range.end();
            if !inside || block.path.len() <= top.path.len() || !block.path.starts_with(&top.path) {
                return Err(ProjectionError::BlocksOverlap);
            }
        }
        open.push(block);
    }
    Ok(())
}

impl ChapterDocument {
    /// Every scope of the chapter: the main flow, then the notes by ID.
    pub fn scopes(&self) -> Vec<TextScope> {
        std::iter::once(TextScope::Main).chain(self.notes.keys().cloned().map(TextScope::Note)).collect()
    }

    /// The projection of the main flow.
    pub fn projection(&self) -> TextProjection {
        project(TextScope::Main, &self.blocks)
    }

    pub fn note_projection(&self, note: &str) -> Result<TextProjection, ProjectionError> {
        let blocks = self.notes.get(note).ok_or_else(|| ProjectionError::MissingNote(note.into()))?;
        Ok(project(TextScope::Note(note.into()), blocks))
    }

    pub fn projection_of(&self, scope: &TextScope) -> Result<TextProjection, ProjectionError> {
        match scope {
            TextScope::Main => Ok(self.projection()),
            TextScope::Note(id) => self.note_projection(id),
        }
    }
}

fn project(scope: TextScope, blocks: &[Block]) -> TextProjection {
    let mut builder = Builder::default();
    with_stack(|| builder.visit(blocks, &mut vec![]));
    let mut anchors = BTreeMap::new();
    for (id, offset) in builder.anchors {
        anchors.entry(id).or_insert(offset);
    }
    let text_hash = sha256_hex(builder.text.as_bytes());
    TextProjection { scope, text: builder.text, blocks: builder.blocks, inlines: builder.inlines, anchors, text_hash }
}

pub(crate) fn utf16_length(text: &str) -> u32 {
    text.encode_utf16().count().try_into().expect("a text has fewer than 2^32 units")
}

/// SHA-256 as lowercase hex.
pub fn sha256_hex(bytes: &[u8]) -> String {
    hex(&Sha256::digest(bytes))
}

pub(crate) fn hex(bytes: &[u8]) -> String {
    use std::fmt::Write;
    bytes.iter().fold(String::with_capacity(bytes.len() * 2), |mut result, byte| {
        let _ = write!(result, "{byte:02x}");
        result
    })
}

#[derive(Default)]
struct Builder {
    text: String,
    /// The length of `text` in UTF-16. The LF before the next text block is not in it yet.
    offset: u32,
    blocks: Vec<BlockRange>,
    inlines: Vec<InlineRange>,
    /// Labels waiting for the first text block of their item.
    labels: Vec<(String, NodePath)>,
    /// In reading order. That of a container is corrected when its extent is known.
    anchors: Vec<(AnchorId, u32)>,
    /// Start of every text block so far, and the end of the last one, to size containers.
    leaf_starts: Vec<u32>,
    last_leaf_end: u32,
}

impl Builder {
    fn visit(&mut self, blocks: &[Block], path: &mut NodePath) {
        for (index, block) in blocks.iter().enumerate() {
            path.push(index as u32);
            let anchor = block.anchor.as_ref();
            match &block.content {
                Content::Heading { inlines, .. } => self.text_block(BlockKind::Heading, anchor, path, inlines),
                Content::Paragraph { inlines } => self.text_block(BlockKind::Paragraph, anchor, path, inlines),
                Content::Quotation { blocks } => {
                    self.container(BlockKind::Quotation, anchor, path, |builder, path| builder.visit(blocks, path));
                }
                Content::List(list) => {
                    self.container(BlockKind::List, anchor, path, |builder, path| builder.list(list, path));
                }
                Content::Image(_) => self.object(BlockKind::Image, anchor, path),
                Content::SceneBreak => self.object(BlockKind::SceneBreak, anchor, path),
            }
            path.pop();
        }
    }

    fn list(&mut self, list: &List, path: &mut NodePath) {
        let first = list.start.unwrap_or(1);
        for (index, item) in list.items.iter().enumerate() {
            path.push(index as u32);
            self.container(BlockKind::ListItem, item.anchor.as_ref(), path, |builder, path| {
                let waiting = builder.labels.len();
                if list.ordered {
                    // Wraps: a document from elsewhere may start near the largest number.
                    let number = list_number(first.wrapping_add(index as i64), list.style);
                    builder.labels.push((format!("{number}. "), path.clone()));
                }
                builder.visit(&item.blocks, path);
                // An item without any text block emits no label.
                builder.labels.truncate(waiting);
            });
            path.pop();
        }
    }

    fn append(&mut self, text: &str) {
        self.text.push_str(text);
        self.offset += utf16_length(text);
    }

    fn register(&mut self, anchor: Option<&AnchorId>) {
        if let Some(anchor) = anchor {
            self.anchors.push((anchor.clone(), self.offset));
        }
    }

    fn object(&mut self, kind: BlockKind, anchor: Option<&AnchorId>, path: &NodePath) {
        self.register(anchor);
        let range = Utf16Range::new(self.offset, 0);
        self.blocks.push(BlockRange { path: path.clone(), kind, range, anchor: anchor.cloned() });
    }

    fn container(
        &mut self,
        kind: BlockKind,
        anchor: Option<&AnchorId>,
        path: &mut NodePath,
        body: impl FnOnce(&mut Self, &mut NodePath),
    ) {
        let (block, slot, leaves) = (self.blocks.len(), self.anchors.len(), self.leaf_starts.len());
        self.object(kind, anchor, path);
        body(self, path);
        if let Some(&start) = self.leaf_starts.get(leaves) {
            self.blocks[block].range = Utf16Range::between(start, self.last_leaf_end);
            if anchor.is_some() {
                self.anchors[slot].1 = start;
            }
        }
    }

    fn text_block(&mut self, kind: BlockKind, anchor: Option<&AnchorId>, path: &mut NodePath, inlines: &[Inline]) {
        if !self.leaf_starts.is_empty() {
            self.append("\n");
        }
        let start = self.offset;
        self.register(anchor);
        for (label, item) in std::mem::take(&mut self.labels) {
            self.inline(InlineKind::ListLabel, &item, &label, Marks::default());
        }
        for (index, inline) in inlines.iter().enumerate() {
            path.push(index as u32);
            match inline {
                Inline::Text(run) => self.inline(InlineKind::Text, path, &run.text, run.marks),
                Inline::Link(link) => {
                    let (slot, start) = (self.inlines.len(), self.offset);
                    self.inline(InlineKind::Link, path, "", Marks::default());
                    for (index, run) in link.runs.iter().enumerate() {
                        path.push(index as u32);
                        self.inline(InlineKind::Text, path, &run.text, run.marks);
                        path.pop();
                    }
                    self.inlines[slot].range = Utf16Range::between(start, self.offset);
                }
                Inline::NoteRef(note) => self.inline(InlineKind::NoteRef, path, &note.label, Marks::default()),
                Inline::HardBreak => self.inline(InlineKind::HardBreak, path, "\n", Marks::default()),
                Inline::Anchor(id) => {
                    self.register(Some(id));
                    self.inline(InlineKind::Anchor, path, "", Marks::default());
                }
            }
            path.pop();
        }
        let range = Utf16Range::between(start, self.offset);
        self.blocks.push(BlockRange { path: path.clone(), kind, range, anchor: anchor.cloned() });
        self.leaf_starts.push(start);
        self.last_leaf_end = self.offset;
    }

    fn inline(&mut self, kind: InlineKind, path: &NodePath, text: &str, marks: Marks) {
        let start = self.offset;
        self.append(text);
        self.inlines.push(InlineRange {
            path: path.clone(),
            kind,
            range: Utf16Range::between(start, self.offset),
            marks,
        });
    }
}

/// The number of an ordered list item. One that a style cannot show is decimal.
pub(crate) fn list_number(number: i64, style: ListStyle) -> String {
    let lower = match style {
        ListStyle::LowerAlpha | ListStyle::UpperAlpha if number >= 1 => {
            // a, b, ..., z, aa, ab, ...
            let mut rest = number;
            let mut letters = vec![];
            while rest > 0 {
                rest -= 1;
                letters.push(char::from(b'a' + (rest % 26) as u8));
                rest /= 26;
            }
            letters.into_iter().rev().collect::<String>()
        }
        ListStyle::LowerRoman | ListStyle::UpperRoman if (1..=3999).contains(&number) => {
            const SYMBOLS: [(i64, &str); 13] = [
                (1000, "m"),
                (900, "cm"),
                (500, "d"),
                (400, "cd"),
                (100, "c"),
                (90, "xc"),
                (50, "l"),
                (40, "xl"),
                (10, "x"),
                (9, "ix"),
                (5, "v"),
                (4, "iv"),
                (1, "i"),
            ];
            let mut rest = number;
            let mut text = String::new();
            for (value, symbol) in SYMBOLS {
                while rest >= value {
                    text.push_str(symbol);
                    rest -= value;
                }
            }
            text
        }
        _ => return number.to_string(),
    };
    if matches!(style, ListStyle::UpperAlpha | ListStyle::UpperRoman) { lower.to_uppercase() } else { lower }
}

/// What an edit did to a text: a common start and end, and what lies between them in the old and the new text. Places
/// before the changed middle stay, those after it move by the change in length, those inside it have no counterpart.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TextEdit {
    /// The text before the edit: only places made in it can be mapped.
    pub from: TextIdentity,
    /// The text after it.
    pub to: TextIdentity,
    pub prefix: u32,
    pub old_length: u32,
    pub new_length: u32,
    pub suffix: u32,
}

impl TextEdit {
    pub fn between(old: &TextProjection, new: &TextProjection) -> Self {
        let before: Vec<u16> = old.text.encode_utf16().collect();
        let after: Vec<u16> = new.text.encode_utf16().collect();
        let mut prefix = before.iter().zip(&after).take_while(|(a, b)| a == b).count();
        // Two emoji can share a half: the change begins and ends between characters.
        if prefix > 0 && (0xD800..0xDC00).contains(&before[prefix - 1]) {
            prefix -= 1;
        }
        let rest = before.len().min(after.len()) - prefix;
        let mut suffix = before.iter().rev().zip(after.iter().rev()).take(rest).take_while(|(a, b)| a == b).count();
        if suffix > 0 && (0xDC00..0xE000).contains(&before[before.len() - suffix]) {
            suffix -= 1;
        }
        Self {
            from: old.identity(),
            to: new.identity(),
            prefix: prefix as u32,
            old_length: before.len() as u32,
            new_length: after.len() as u32,
            suffix: suffix as u32,
        }
    }

    /// Where `range` of the old text is in the new one, unless the edit touched it.
    pub fn map(&self, range: Utf16Range) -> Option<Utf16Range> {
        if range.end() <= self.prefix {
            Some(range)
        } else if range.location >= self.old_length - self.suffix {
            Some(Utf16Range::new(range.location + self.new_length - self.old_length, range.length))
        } else {
            None
        }
    }
}
