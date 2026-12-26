use std::collections::HashMap;

use super::converter::{ConvertedChapter, Place};
use crate::book::ChapterId;
use crate::document::*;
use crate::report::*;

/// Puts anchors in place of the source fragments in provisional links, once every chapter has its IDs. A target that
/// cannot be found becomes the start of its chapter, which the report says.
pub struct LinkResolver {
    /// By the ID provisional links use for a document, the place of each fragment and the chapter that holds it.
    places: HashMap<ChapterId, HashMap<String, (ChapterId, Place)>>,
}

pub enum Resolved {
    Start,
    /// In the chapter that holds it, which can be a later part of the document the link names.
    Anchor(ChapterId, AnchorId),
    /// The fragment names a detached note, which has no place in the main flow.
    Note,
    Missing,
}

impl LinkResolver {
    pub fn new(chapters: &[ConvertedChapter]) -> Self {
        let mut places: HashMap<_, HashMap<_, _>> = HashMap::new();
        for chapter in chapters {
            let own = places.entry(chapter.split_from.as_ref().unwrap_or(&chapter.id).clone()).or_default();
            for (name, place) in &chapter.fragments {
                own.entry(name.clone()).or_insert_with(|| (chapter.id.clone(), place.clone()));
            }
        }
        Self { places }
    }

    pub fn resolve(&self, chapter: &str, fragment: Option<&str>) -> Resolved {
        let Some(fragment) = fragment.filter(|fragment| !fragment.is_empty()) else { return Resolved::Start };
        match self.places.get(chapter).and_then(|places| places.get(fragment)) {
            Some((holder, Place::Anchor(id))) => Resolved::Anchor(holder.clone(), id.clone()),
            Some((_, Place::Start)) => Resolved::Start,
            Some((_, Place::Note(_))) => Resolved::Note,
            None => Resolved::Missing,
        }
    }

    pub fn resolve_links(&self, chapter: &mut ConvertedChapter, report: &mut ImportReport) {
        let ConvertedChapter { id: own, path, document, .. } = chapter;
        let mut lost = |resolved: &Resolved, fragment: &str| match resolved {
            Resolved::Note => report.add(Severity::Loss, IssueKind::DetachedNoteLink, Some(path), fragment),
            _ => report.add(Severity::Warning, IssueKind::MissingAnchor, Some(path), fragment),
        };
        document.for_each_inlines_mut(&mut |inlines| {
            for inline in inlines {
                match inline {
                    Inline::Link(Link { target: target @ LinkTarget::Entry { .. }, .. }) => {
                        let LinkTarget::Entry { entry, anchor } = target else { continue };
                        match self.resolve(entry, anchor.as_deref()) {
                            Resolved::Anchor(holder, id) if holder == *own => *target = LinkTarget::Anchor(id),
                            Resolved::Anchor(holder, id) => (*entry, *anchor) = (holder, Some(id)),
                            Resolved::Start => *anchor = None,
                            resolved => lost(&resolved, &anchor.take().unwrap_or_default()),
                        }
                    }
                    Inline::NoteRef(NoteRef { label, target: NoteTarget::Qualified { entry, anchor } }) => {
                        match self.resolve(entry, Some(anchor)) {
                            Resolved::Anchor(holder, id) => (*entry, *anchor) = (holder, id),
                            resolved => {
                                lost(&resolved, anchor);
                                // The label stays as a link to the start of the chapter.
                                let target = LinkTarget::Entry { entry: std::mem::take(entry), anchor: None };
                                let run = TextRun { text: std::mem::take(label), ..TextRun::default() };
                                *inline = Inline::Link(Link { target, runs: vec![run] });
                            }
                        }
                    }
                    _ => {}
                }
            }
        });
    }
}
