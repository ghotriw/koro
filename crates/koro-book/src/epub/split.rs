use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use super::converter::{ConvertedChapter, Place};
use super::package::RawContentsItem;
use crate::document::*;
use crate::report::*;

/// How much memory, about, the copies of notes for the chapters of one book can take. A large note that a thousand
/// chapters reference would need gigabytes.
pub const MAX_COPIES: usize = 32 << 20;

impl ConvertedChapter {
    /// Cuts the document into chapters where two or more items of the contents lead to different blocks of it. Items
    /// nested under one that leads into the document are sections and cut nothing; under one without a place here (a
    /// group, a missing fragment, a link to another file) they do. Text before the first cut is a chapter of its own.
    /// The first part keeps the ID.
    ///
    /// A document whose notes would need more than what is left of `copies` stays whole.
    pub fn split(self, contents: &[RawContentsItem], copies: &mut usize, report: &mut ImportReport) -> Vec<Self> {
        let mut block_of_anchor = HashMap::new();
        for (index, block) in self.document.blocks.iter().enumerate() {
            for_each_anchor(std::slice::from_ref(block), &mut |anchor| {
                block_of_anchor.insert(anchor.clone(), index);
            });
        }
        let mut starts = BTreeSet::new();
        {
            let places: HashMap<&str, &Place> = self.fragments.iter().map(|(name, at)| (name.as_str(), at)).collect();
            let block_of = |item: &RawContentsItem| {
                if item.path.as_ref() != Some(&self.path) {
                    return None;
                }
                match item.fragment.as_deref().filter(|fragment| !fragment.is_empty()) {
                    None => Some(0),
                    Some(fragment) => match places.get(fragment)? {
                        Place::Start => Some(0),
                        Place::Anchor(id) => block_of_anchor.get(id).copied(),
                        Place::Note(_) => None,
                    },
                }
            };
            let mut waiting: Vec<_> = contents.iter().collect();
            while let Some(item) = waiting.pop() {
                match block_of(item) {
                    Some(block) => {
                        starts.insert(block);
                    }
                    None => waiting.extend(&item.children),
                }
            }
        }
        if starts.len() < 2 {
            return vec![self];
        }
        starts.insert(0);
        let starts: Vec<usize> = starts.into_iter().collect();

        let notes = &self.document.notes;
        let sizes: HashMap<&str, usize> = notes.iter().map(|(id, note)| (id.as_str(), size(note))).collect();
        let mut seen = HashSet::new();
        let mut needed = 0usize;
        let ends = starts.iter().skip(1).copied().chain([self.document.blocks.len()]);
        for (&start, end) in starts.iter().zip(ends) {
            for id in notes_referenced_from(&self.document.blocks[start..end], notes) {
                if !seen.insert(id) {
                    needed = needed.saturating_add(sizes[id]);
                }
            }
        }
        let Some(left) = copies.checked_sub(needed) else {
            let message = "the file is one chapter: its notes are too large to be copied to several";
            report.add(Severity::Warning, IssueKind::Contents, Some(&self.path), message);
            return vec![self];
        };
        *copies = left;

        let copy = |ids: BTreeSet<&str>, notes: &BTreeMap<String, Vec<Block>>| -> BTreeMap<String, Vec<Block>> {
            ids.into_iter().map(|id| (id.to_owned(), notes[id].clone())).collect()
        };
        let ChapterDocument { language, mut blocks, notes } = self.document;
        let mut parts: Vec<Self> = vec![];
        for (index, &start) in starts.iter().enumerate().rev() {
            let blocks = blocks.split_off(start);
            parts.push(Self {
                id: if index == 0 { self.id.clone() } else { format!("{}-{}", self.id, index + 1) },
                path: self.path.clone(),
                is_primary: self.is_primary,
                document: ChapterDocument {
                    language: language.clone(),
                    notes: copy(notes_referenced_from(&blocks, &notes), &notes),
                    blocks,
                },
                fragments: vec![],
                split_from: (index > 0).then(|| self.id.clone()),
            });
        }
        parts.reverse();

        // Notes that only other unreferenced notes name belong to no part. The first keeps them, with the notes they
        // reference, even when another part has those too.
        for (id, note) in &notes {
            if !parts.iter().any(|part| part.document.notes.contains_key(id)) {
                let referenced = copy(notes_referenced_from(note, &notes), &notes);
                let own = &mut parts[0].document.notes;
                own.insert(id.clone(), note.clone());
                own.extend(referenced);
            }
        }

        // A note that several parts reference is copied to each; its fragments lead to the first.
        let part_of_anchor: HashMap<AnchorId, usize> = block_of_anchor
            .into_iter()
            .map(|(anchor, block)| (anchor, starts.partition_point(|&start| start <= block) - 1))
            .collect();
        let mut part_of_note = HashMap::new();
        for (index, part) in parts.iter().enumerate() {
            for id in part.document.notes.keys() {
                if !part_of_note.contains_key(id) {
                    part_of_note.insert(id.clone(), index);
                }
            }
        }
        for (name, place) in self.fragments {
            let part = match &place {
                Place::Start => None,
                Place::Anchor(id) => part_of_anchor.get(id),
                Place::Note(id) => part_of_note.get(id),
            };
            parts[part.copied().unwrap_or(0)].fragments.push((name, place));
        }
        parts
    }
}

/// The notes that the blocks reference, directly or from inside another note.
fn notes_referenced_from<'a>(blocks: &'a [Block], notes: &'a BTreeMap<String, Vec<Block>>) -> BTreeSet<&'a str> {
    let mut result = BTreeSet::new();
    let mut waiting = vec![blocks];
    while let Some(next) = waiting.pop() {
        let mut targets = vec![];
        collect_targets(next, &mut targets);
        for target in targets {
            if let Target::Note(NoteTarget::Local(id)) = target
                && let Some(note) = notes.get(id)
                && result.insert(id.as_str())
            {
                waiting.push(note);
            }
        }
    }
    result
}

/// About how much memory the blocks take.
fn size(blocks: &[Block]) -> usize {
    let run = |run: &TextRun| size_of::<TextRun>() + run.text.len();
    let inline = |inline: &Inline| {
        size_of::<Inline>()
            + match inline {
                Inline::Text(text) => text.text.len(),
                Inline::Link(link) => link.runs.iter().map(run).sum(),
                _ => 0,
            }
    };
    let block = |block: &Block| {
        size_of::<Block>()
            + match &block.content {
                Content::Heading { inlines, .. } | Content::Paragraph { inlines } => inlines.iter().map(inline).sum(),
                Content::Quotation { blocks } => size(blocks),
                Content::List(list) => {
                    list.items.iter().map(|item| size_of::<ListItem>() + size(&item.blocks)).sum::<usize>()
                }
                Content::Image(_) | Content::SceneBreak => 0,
            }
    };
    blocks.iter().map(block).sum()
}
