use super::epub_builder::*;
use super::fixtures::*;
use crate::*;

fn notes(chapter: &Chapter) -> Vec<&str> {
    chapter.document.notes.keys().map(String::as_str).collect()
}

/// Every target inside the book, notes last.
fn targets(chapter: &Chapter) -> Vec<String> {
    let name = |target: &Target| match target {
        Target::Link(LinkTarget::Anchor(id)) | Target::Note(NoteTarget::Local(id)) => id.clone(),
        Target::Link(LinkTarget::Entry { entry, anchor }) => {
            format!("{entry}#{}", anchor.as_deref().unwrap_or_default())
        }
        other => panic!("{other:?}"),
    };
    chapter.document.targets().iter().map(name).collect()
}

#[test]
fn a_marked_note_that_the_chapter_references_is_detached() {
    let book = Epub::one(
        r##"<p>Claim<a id="r1" epub:type="noteref" href="#fn1">1</a> and more.</p>
        <aside epub:type="footnote" id="fn1"><p>The note text.</p><p><a href="#r1">back</a></p></aside>
        <aside id="box"><p>A sidebar, not a note.</p></aside>"##,
    )
    .import()
    .book;
    let document = &book.chapters[0].document;
    assert_eq!(texts(&book), ["Claim1 and more.\nA sidebar, not a note."]);
    assert_eq!(notes(&book.chapters[0]), ["n1"]);
    assert_eq!(document.note_projection("n1").unwrap().text(), "The note text.\nback");
    assert!(inlines(&document.blocks[0]).contains(&local("1", "n1")));
    // The fragment of the note leads to the note, the link back into the main flow.
    let note = reference(&book, "fn1");
    assert_eq!((note.note.as_deref(), &note.anchor), (Some("n1"), &None));
    let back = link(LinkTarget::Anchor(anchor_of(&book, "r1")), "back");
    assert_eq!(inlines(&document.notes["n1"][1]), [back]);
}

#[test]
fn links_and_notes_of_a_split_file_lead_to_the_chapter_that_has_them() {
    let mut epub = Epub::of(&[
        (
            "a.xhtml",
            r##"<h1 id="one">One</h1><p>See <a href="#in2">two</a>, <a href="#in1">here</a><a href="#f1">1</a>.</p>
            <p id="in1">Place.</p>
            <h1 id="two">Two</h1><p id="in2">Back to <a href="a.xhtml#in1">one</a><a href="#f1">1</a><a href="#f2">2</a>.</p>
            <aside epub:type="footnote" id="f1"><p>Shared.</p></aside>
            <aside epub:type="footnote" id="f2"><p>Second. <a href="#one">up</a></p></aside>"##,
        ),
        ("b.xhtml", r#"<p><a href="a.xhtml#in2">far</a> <a href="a.xhtml">top</a></p>"#),
    ]);
    epub.contents(vec![nav("One", "a.xhtml#one"), nav("Two", "a.xhtml#two"), nav("B", "b.xhtml")]);
    let book = epub.import().book;
    let [one, two, b] = &book.chapters[..] else { panic!() };
    let [in1, in2, top] = ["in1", "in2", "one"].map(|fragment| anchor_of(&book, fragment));
    assert_eq!(targets(one), [format!("{}#{in2}", two.id), in1.clone(), "n1".into()]);
    assert_eq!(targets(two), [format!("{}#{in1}", one.id), "n1".into(), "n2".into(), format!("{}#{top}", one.id)]);
    assert_eq!(targets(b), [format!("{}#{in2}", two.id), format!("{}#", one.id)]);
    assert_eq!((notes(one), notes(two)), (vec!["n1"], vec!["n1", "n2"]));
    assert_eq!(reference(&book, "f2").chapter, two.id);
}

#[test]
fn notes_of_a_split_file_that_nothing_reaches_keep_those_they_reference() {
    let mut epub = Epub::one(
        r##"<h1 id="one">One</h1><p>Text.</p>
        <h1 id="two">Two</h1><p>See<a href="#c">3</a>.</p>
        <aside epub:type="footnote" id="a"><p>A<a href="#b">2</a><a href="#c">3</a></p></aside>
        <aside epub:type="footnote" id="b"><p>B<a href="#a">1</a></p></aside>
        <aside epub:type="footnote" id="c"><p>C</p></aside>"##,
    );
    epub.contents(vec![nav("One", "a.xhtml#one"), nav("Two", "a.xhtml#two")]);
    let book = epub.import().book;
    assert_eq!(book.chapters.iter().map(notes).collect::<Vec<_>>(), [vec!["n1", "n2", "n3"], vec!["n3"]]);
}

#[test]
fn an_aside_without_a_mark_or_without_a_reference_stays() {
    for (body, text) in [
        (r##"<p>See<a href="#box">1</a>.</p><aside id="box"><p>Sidebar.</p></aside>"##, "See1.\nSidebar."),
        (r#"<p>Text.</p><aside epub:type="footnote" id="fn1"><p>Orphan.</p></aside>"#, "Text.\nOrphan."),
    ] {
        let book = Epub::one(body).import().book;
        assert!(book.chapters[0].document.notes.is_empty());
        assert_eq!(texts(&book), [text]);
    }
}

#[test]
fn notes_can_be_items_of_a_list_or_marked_by_a_role() {
    let book = Epub::one(
        r##"<p>A<a href="#e1">1</a> B<a href="#e2">2</a> C<a href="#e3">[3]</a> A again<a href="#e1">1</a></p>
        <ol><li id="e1" epub:type="endnote">One.</li><li id="e2" epub:type="rearnote">Two.</li></ol>
        <div role="doc-footnote" id="e3"><p>Three.</p></div>"##,
    )
    .import()
    .book;
    assert_eq!(texts(&book), ["A1 B2 C[3] A again1"]);
    assert_eq!(notes(&book.chapters[0]), ["n1", "n2", "n3"]);
    assert_eq!(targets(&book.chapters[0]), ["n1", "n2", "n3", "n1"]);
}

#[test]
fn notes_in_another_file_stay_in_its_chapter() {
    let book = Epub::of(&[
        (
            "a.xhtml",
            r#"<p>Marked<a epub:type="noteref" href="notes.xhtml#n7">7</a> and unmarked<a href="notes.xhtml#n8">8</a>.</p>"#,
        ),
        (
            "notes.xhtml",
            r#"<h1>Notes</h1>
            <aside epub:type="footnote" id="n7"><p>Seven.</p></aside>
            <aside epub:type="footnote" id="n8"><p>Eight <a href="a.xhtml">back</a>.</p></aside>"#,
        ),
    ])
    .import()
    .book;
    assert_eq!(texts(&book)[1], "Notes\nSeven.\nEight back.");
    assert!(book.chapters[1].document.notes.is_empty());
    let first = inlines(&book.chapters[0].document.blocks[0]);
    assert!(first.contains(&qualified("7", "c2", &anchor_of(&book, "n7"))));
    assert!(first.contains(&link(entry("c2", Some(&anchor_of(&book, "n8"))), "8")));
}

#[test]
fn links_lead_inside_and_between_chapters() {
    let book = Epub::of(&[
        (
            "a.xhtml",
            r##"<p id="top"><a href="#top">self</a><a href="b.xhtml#deep">deep</a><a href="b.xhtml">file</a>
            <a href="https://example.com/x?y=1#z">web</a><a href="mailto:a@b.c">mail</a></p>"##,
        ),
        ("b.xhtml", r#"<p>Intro.</p><p id="deep">Deep.</p>"#),
    ])
    .import()
    .book;
    let expected = [
        link(LinkTarget::Anchor(anchor_of(&book, "top")), "self"),
        link(entry("c2", Some(&anchor_of(&book, "deep"))), "deep"),
        link(entry("c2", None), "file"),
        t(" "),
        link(external("https://example.com/x?y=1#z"), "web"),
        link(external("mailto:a@b.c"), "mail"),
    ];
    assert_eq!(inlines(&book.chapters[0].document.blocks[0]), expected);
}

#[test]
fn a_link_to_nowhere_keeps_its_text_and_is_reported() {
    let ImportedBook { book, report, .. } = Epub::of(&[
        (
            "a.xhtml",
            r#"<p><a href="nowhere.xhtml">gone</a> <a href="b.xhtml#none">half</a> <a href="javascript:x()">script</a>
            <a href="../../outside.xhtml">out</a></p>"#,
        ),
        ("b.xhtml", "<p>B.</p>"),
    ])
    .import();
    assert_eq!(texts(&book)[0], "gone half script out");
    for kind in [IssueKind::BrokenLink, IssueKind::MissingAnchor, IssueKind::UnsafeReference] {
        assert!(report.issues.iter().any(|issue| issue.kind == kind));
    }
    assert!(inlines(&book.chapters[0].document.blocks[0]).contains(&link(entry("c2", None), "half")));
}

#[test]
fn a_place_inside_a_detached_note_leads_to_the_note() {
    let ImportedBook { book, report, .. } = Epub::one(
        r##"<p>x<a href="#f1">1</a> <a href="#p1">inner</a></p>
        <aside epub:type="footnote" id="f1"><p id="p1">Note.</p></aside>"##,
    )
    .import();
    let place = reference(&book, "p1");
    assert_eq!((place.note.as_deref(), &place.anchor), (Some("n1"), &None));
    assert!(report.of(Severity::Loss).any(|issue| issue.kind == IssueKind::DetachedNoteLink));
}

#[test]
fn an_image_in_a_note_reference_is_reported() {
    let body = r##"<p>x<a href="#f1">1<img src="i.png"/></a></p><aside epub:type="footnote" id="f1"><p>N</p></aside>"##;
    let report = Epub::one(body).import().report;
    assert!(report.of(Severity::Loss).any(|issue| issue.detail.contains("image")));
}

#[test]
fn a_large_note_is_not_copied_to_a_thousand_chapters() {
    let chapters: String = (0..1000).map(|n| format!(r##"<h1 id="h{n}">T</h1><p>x<a href="#f">1</a></p>"##)).collect();
    let note = "word ".repeat(200_000);
    let mut epub = Epub::one(&format!(r#"{chapters}<aside epub:type="footnote" id="f"><p>{note}</p></aside>"#));
    epub.contents((0..1000).map(|n| nav("T", format!("a.xhtml#h{n}").leak())).collect());
    let ImportedBook { book, report, .. } = epub.import();
    assert_eq!(book.chapters.len(), 1);
    assert!(book.contents.iter().all(|item| item.target.as_ref().unwrap().anchor.is_some()));
    assert!(report.of(Severity::Warning).any(|issue| issue.detail.contains("one chapter")));
}
