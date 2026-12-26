use std::collections::HashMap;
use std::ops::ControlFlow;

use super::epub_builder::*;
use super::fixtures::*;
use crate::*;

fn image_book() -> (Built, ImportedBook, Resource) {
    let mut epub = Epub::one(r#"<p>Text.</p><img src="cover.png" alt="A"/>"#);
    epub.image("cover.png", &[1, 2, 3, 4]);
    let built = epub.build();
    let imported = built.import().unwrap();
    let resource = imported.book.resources[0].clone();
    (built, imported, resource)
}

fn files(folder: &std::path::Path) -> Vec<String> {
    std::fs::read_dir(folder).unwrap().map(|file| file.unwrap().file_name().into_string().unwrap()).collect()
}

#[test]
fn a_resource_goes_to_a_file_named_by_its_hash() {
    let (built, mut imported, resource) = image_book();
    let folder = built.folder("out");
    let path = imported.archive.write(&resource, &folder).unwrap();
    assert_eq!(std::fs::read(path).unwrap(), [1, 2, 3, 4]);
    // No half-written file stays beside it.
    assert_eq!(files(&folder), [resource.hash]);
}

#[test]
fn a_file_with_other_bytes_than_the_hash_is_refused_and_removed() {
    let (built, mut imported, resource) = image_book();
    let folder = built.folder("out");
    let other = Resource { hash: "0".repeat(64), ..resource };
    let written = imported.archive.write(&other, &folder);
    assert!(matches!(written, Err(ImportError::ResourceHashMismatch(path)) if path == other.path));
    assert!(files(&folder).is_empty());
}

#[test]
fn a_file_that_is_there_stays() {
    let (built, mut imported, resource) = image_book();
    let folder = built.folder("out");
    std::fs::write(folder.join(&resource.hash), [9]).unwrap();
    let path = imported.archive.write(&resource, &folder).unwrap();
    assert_eq!(std::fs::read(path).unwrap(), [9]);
}

#[test]
fn an_import_reports_its_progress_and_can_be_stopped() {
    let book = Epub::of(&[("a.xhtml", "a"), ("b.xhtml", "b"), ("c.xhtml", "c"), ("d.xhtml", "d")]).build();
    let mut seen = vec![];
    import_epub(&book.path, ImportOptions::default(), &mut |share| {
        seen.push(share);
        ControlFlow::Continue(())
    })
    .unwrap();
    assert_eq!(seen, [0.0, 0.25, 0.5, 0.75]);
    let stopped = import_epub(&book.path, ImportOptions::default(), &mut |share| {
        if share < 0.5 { ControlFlow::Continue(()) } else { ControlFlow::Break(()) }
    });
    assert!(matches!(stopped, Err(ImportError::Cancelled)));
}

#[test]
fn chapter_ids_are_replaced_in_links_and_note_references_only() {
    let mut document = document(vec![
        paragraph(vec![
            link(entry("c2", Some("a1")), "there"),
            qualified("1", "c3", "n"),
            local("2", "c2"),
            link(LinkTarget::Anchor("c2".into()), "here"),
        ]),
        quotation(vec![paragraph(vec![link(entry("c9", None), "x")])]),
    ]);
    document.replace_chapter_ids(&HashMap::from([("c2".into(), "E2".into()), ("c3".into(), "E3".into())]));
    let expected = [
        link(entry("E2", Some("a1")), "there"),
        qualified("1", "E3", "n"),
        local("2", "c2"),
        link(LinkTarget::Anchor("c2".into()), "here"),
    ];
    assert_eq!(inlines(&document.blocks[0]), expected);
    assert_eq!(document.blocks[1], quotation(vec![paragraph(vec![link(entry("c9", None), "x")])]));
}

#[test]
fn a_note_reference_is_found_by_its_path() {
    let inside = quotation(vec![paragraph(vec![t("Q "), local("7", "n7")])]);
    let document =
        document(vec![para("First."), numbered(None, vec![item(vec![para("Item")]), item(vec![para("Two"), inside])])]);
    let projection = document.projection();
    let inline = projection.inlines().iter().find(|inline| inline.kind == InlineKind::NoteRef).unwrap();
    assert_eq!(document.note_ref_at(&inline.path).unwrap().label, "7");
    assert_eq!(document.note_ref_at(&[0, 0]), None);
    assert_eq!(document.note_ref_at(&[9]), None);
}

#[test]
fn the_hash_is_that_of_the_file() {
    let (built, imported, _) = image_book();
    let bytes = std::fs::read(&built.path).unwrap();
    assert_eq!(imported.book.source.file_hash, crate::projection::sha256_hex(&bytes));
}
