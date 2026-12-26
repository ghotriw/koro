//! The check that no text is lost or doubled: the text a reader sees in a source document, found by a walk of its own,
//! against what the importer kept. ASCII white space does not count, nor do soft hyphens, which the importer removes.

use std::collections::{HashMap, HashSet};

use crate::epub::{Element, Node, is_hidden, parse_xml};
use crate::*;

fn visible(data: &[u8], path: &str) -> String {
    fn walk(element: &Element, result: &mut String) {
        if matches!(element.name.as_str(), "head" | "script" | "style" | "template" | "title") || is_hidden(element) {
            return;
        }
        for child in &element.children {
            match child {
                Node::Text(text) => {
                    result.extend(text.chars().filter(|c| !c.is_ascii_whitespace() && *c != '\u{AD}'));
                }
                Node::Element(inner) => walk(inner, result),
            }
        }
    }
    let mut result = String::new();
    walk(&parse_xml(data, path, 256, true).unwrap(), &mut result);
    result
}

/// Without white space and without the numbers of lists.
fn kept(projection: &TextProjection) -> String {
    let mut units: Vec<u16> = projection.text().encode_utf16().collect();
    for label in projection.inlines().iter().filter(|inline| inline.kind == InlineKind::ListLabel) {
        units[label.range.location as usize..label.range.end() as usize].fill(b' '.into());
    }
    String::from_utf16(&units).unwrap().chars().filter(|c| !c.is_ascii_whitespace()).collect()
}

fn sorted(text: &str) -> Vec<char> {
    let mut chars: Vec<_> = text.chars().collect();
    chars.sort_unstable();
    chars
}

/// Without detached notes the order must be the same too. A note copied to several chapters counts once.
pub fn assert_nothing_lost(book: &BookDocument, sources: &[(String, &[u8])]) {
    let paths: HashMap<_, _> = book.source_references.iter().map(|r| (&r.chapter, &r.path)).collect();
    for (path, data) in sources {
        let (mut main, mut notes, mut seen) = (String::new(), String::new(), HashSet::new());
        for chapter in book.chapters.iter().filter(|chapter| paths[&chapter.id] == path) {
            main += &kept(&chapter.document.projection());
            for id in chapter.document.notes.keys().filter(|id| seen.insert(id.as_str())) {
                notes += &kept(&chapter.document.note_projection(id).unwrap());
            }
        }
        let source = visible(data, path);
        if notes.is_empty() {
            assert_eq!(main, source, "{path}");
        } else {
            assert_eq!(sorted(&(main + &notes)), sorted(&source), "{path}");
        }
    }
}
