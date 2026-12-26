//! Everything an import makes, a line for each thing. `tools/swift-import` writes the same lines.

use std::fmt::{Debug, Write};

use koro_book::*;

fn or_dash(value: Option<&String>) -> &str {
    value.map_or("-", String::as_str)
}

/// The name of an enum's case as Swift writes it.
fn case(value: impl Debug) -> String {
    let name = format!("{value:?}");
    name[..1].to_lowercase() + &name[1..]
}

pub fn book(imported: &ImportedBook) {
    let ImportedBook { book, report, .. } = imported;
    println!("title {}", book.metadata.title);
    println!("language {}", or_dash(book.metadata.language.as_ref()));
    for credit in &book.metadata.credits {
        println!("credit {} {}", credit.role, credit.name);
    }
    println!("cover {}", or_dash(book.cover.as_ref()));
    println!("file {}", book.source.file_hash);
    contents(&book.contents, 0);
    for resource in &book.resources {
        println!("resource {} {} {} {}", resource.id, resource.media_type, resource.hash, resource.path);
    }
    for chapter in &book.chapters {
        println!("chapter {} {} {}", chapter.id, chapter.is_primary, or_dash(chapter.title.as_ref()));
        document(&chapter.document);
    }
    for SourceReference { path, fragment, chapter, anchor, note } in &book.source_references {
        let [fragment, anchor, note] = [fragment, anchor, note].map(|value| or_dash(value.as_ref()));
        println!("reference {path} {fragment} {chapter} {anchor} {note}");
    }
    for ImportIssue { severity, kind, path, detail, count } in &report.issues {
        println!("issue {} {} {} {count} {detail}", case(severity), case(kind), or_dash(path.as_ref()));
    }
}

fn contents(items: &[ContentsItem], depth: usize) {
    for item in items {
        let target = item.target.as_ref();
        let target = target.map(|target| format!("{}#{}", target.chapter, or_dash(target.anchor.as_ref())));
        println!("contents {depth} {} {}", or_dash(target.as_ref()), item.label);
        contents(&item.children, depth + 1);
    }
}

pub fn document(document: &ChapterDocument) {
    println!("document {}", String::from_utf8_lossy(&document.to_json()));
    for scope in document.scopes() {
        let Ok(projection) = document.projection_of(&scope) else { continue };
        let mut line = format!("text {} {} |", projection.length(), projection.text_hash());
        let mut range = |path: &[u32], kind: String, range: Utf16Range| {
            let path: Vec<String> = path.iter().map(u32::to_string).collect();
            let _ = write!(line, " {} {kind} {} {}", path.join("."), range.location, range.end());
        };
        for block in projection.blocks() {
            range(&block.path, case(block.kind), block.range);
        }
        for inline in projection.inlines() {
            let marks = [(inline.marks.emphasis, "+e"), (inline.marks.strong, "+s")];
            let marks: String = marks.into_iter().filter(|(set, _)| *set).map(|(_, name)| name).collect();
            range(&inline.path, case(inline.kind) + &marks, inline.range);
        }
        for (id, offset) in projection.anchors() {
            let _ = write!(line, " {id}={offset}");
        }
        println!("{line}");
    }
}
