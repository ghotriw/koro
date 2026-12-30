use super::epub_builder::*;
use super::fixtures::*;
use crate::*;

fn labels(items: &[ContentsItem]) -> Vec<&str> {
    items.iter().map(|item| item.label.as_str()).collect()
}

fn chapter_of(item: &ContentsItem) -> &str {
    &item.target.as_ref().unwrap().chapter
}

#[test]
fn metadata_the_order_of_the_spine_and_contents_are_read() {
    let mut epub = Epub::of(&[
        ("one.xhtml", "<h1>First</h1><p>Alpha.</p>"),
        ("two.xhtml", r#"<h1 id="t">Second</h1><p>Beta.</p>"#),
    ]);
    epub.metadata =
        r#"<dc:contributor opf:role="edt">Eve Editor</dc:contributor><dc:publisher>Pub</dc:publisher>"#.into();
    // The contents have another order than the spine.
    epub.contents(vec![nav("The second", "two.xhtml#t"), nav("The first", "one.xhtml")]);
    let book = epub.import().book;
    assert_eq!((book.metadata.title.as_str(), book.metadata.language.as_deref()), ("Test Book", Some("en")));
    let credits: Vec<_> = book.metadata.credits.iter().map(|c| (c.name.as_str(), c.role.as_str())).collect();
    assert_eq!(credits, [("Ann Author", "author"), ("Eve Editor", "editor"), ("Pub", "publisher")]);
    assert_eq!(ids(&book), ["c1", "c2"]);
    assert_eq!(texts(&book), ["First\nAlpha.", "Second\nBeta."]);
    assert_eq!(titles(&book), [Some("The first"), Some("The second")]);
    let target = book.contents[0].target.as_ref().unwrap();
    assert_eq!(target.chapter, "c2");
    assert_eq!(book.chapters[1].document.projection().anchors()[target.anchor.as_ref().unwrap()], 0);
    assert_eq!((book.source.format.as_str(), book.source.file_hash.len()), ("epub", 64));
}

#[test]
fn refinements_of_epub_3_name_the_title_and_the_roles() {
    let mut epub = Epub::one("<p>Text.</p>");
    epub.title = None;
    epub.metadata = r##"<dc:title id="s">Subtitle</dc:title><dc:title id="m">Main</dc:title>
        <meta refines="#s" property="title-type">subtitle</meta><meta refines="#m" property="title-type">main</meta>
        <dc:contributor id="t">Tom</dc:contributor><meta refines="#t" property="role">trl</meta>
        <dc:contributor id="a">Amy</dc:contributor><meta refines="#a" property="role">adp</meta>"##
        .into();
    let metadata = epub.import().book.metadata;
    assert_eq!(metadata.title, "Main");
    let roles: Vec<_> = metadata.credits.iter().map(|credit| credit.role.as_str()).collect();
    assert_eq!(roles, ["author", "translator", "adp"]);
}

#[test]
fn the_description_is_plain_text() {
    for (source, expected) in [
        ("", None),
        ("  \n ", None),
        ("&lt;p&gt;&amp;nbsp;&lt;/p&gt;", None),
        ("One  line,\nanother.\n\n\n  A paragraph.", Some("One line,\nanother.\n\nA paragraph.")),
        (
            "&lt;div&gt;&lt;p class=\"a\"&gt;&lt;b&gt;Bo&lt;/b&gt;ld\ntext&lt;BR/&gt;next&lt;/p&gt;\n&lt;P&gt;Tom &amp;amp; Jo&amp;#8217;s",
            Some("Bold text\nnext\n\nTom & Jo’s"),
        ),
        // Not escaped, and in CDATA.
        ("<p>One</p><p>Two</p>", Some("One\n\nTwo")),
        ("<![CDATA[<ul><li>One</li><li>Two</li></ul><!-- no -->]]>", Some("One\n\nTwo")),
        ("One<br/>Two", Some("One\nTwo")),
        ("<![CDATA[<span title=\"A > B\" lang = 'e>n'>Text</span> it's]]>", Some("Text it's")),
        ("<![CDATA[<p class=\"a>One</p><p>Two</p>]]>", Some("One\n\nTwo")),
        ("<![CDATA[<!-- One <b>two</b>]]>", Some("<!-- One two")),
        (
            "<![CDATA[<table><tr><th>Volume</th><td>One</td></tr><tr><td>Two</td></tr></table>]]>",
            Some("Volume One\n\nTwo"),
        ),
        ("&lt;b&gt;Contact&lt;/b&gt; &lt;a@example.com&gt;, &lt;b-c&gt;", Some("Contact <a@example.com>, <b-c>")),
        (
            "<![CDATA[<!DOCTYPE html>\n<html><HEAD><title>T</title><style>p > b { color: red }</style></head><body><p>One</p>\
             <script>if (1 < 2) {}</script>Two</body></html>]]>",
            Some("One\n\nTwo"),
        ),
        ("<style>p {}</style><p>One</p>", Some("One")),
        ("<![CDATA[</style>One<style>p {}</style>]]>", Some("</style>One")),
        ("The &lt;head&gt; of &lt;header&gt;\nand &lt;/style&gt;", Some("The <head> of <header>\nand </style>")),
        // No markup and no references.
        ("I &lt;3 R&amp;D; press &lt;Enter&gt; if 1 &lt; 2", Some("I <3 R&D; press <Enter> if 1 < 2")),
        ("&amp;lt;p&amp;gt;", Some("<p>")),
    ] {
        let mut epub = Epub::one("<p>Text.</p>");
        epub.metadata = format!("<dc:description>{source}</dc:description>");
        assert_eq!(epub.import().book.metadata.description.as_deref(), expected, "{source}");
    }
    let mut epub = Epub::one("<p>Text.</p>");
    epub.metadata = "<dc:description/><dc:description>Second</dc:description>".into();
    assert_eq!(epub.import().book.metadata.description.as_deref(), Some("Second"));
}

/// Were the rest of the text read again at each of them, this would take minutes.
#[test]
fn a_damaged_description_takes_no_longer() {
    for part in ["&amp;", "&lt;", "&lt;b ", "&lt;!--", "&lt;style&gt;", "&lt;!doctype ", "&lt;a t=\"&gt;\""] {
        let mut epub = Epub::one("<p>Text.</p>");
        epub.metadata = format!("<dc:description>{}</dc:description>", part.repeat(500_000));
        assert!(epub.import().book.metadata.description.is_some(), "{part}");
    }
}

#[test]
fn a_book_needs_no_contents() {
    let epub = Epub::of(&[("a.xhtml", "<h1>Alpha</h1><p>Text.</p>"), ("b.xhtml", "<p>No heading here.</p>")]);
    let book = epub.import().book;
    assert!(book.contents.is_empty());
    assert_eq!(titles(&book), [Some("Alpha"), None]);
}

#[test]
fn contents_whose_items_all_lead_to_the_start_of_one_file_are_dropped() {
    let mut epub = Epub::of(&[("a.xhtml", "<p>Alpha.</p>"), ("b.xhtml", "<p>Beta.</p>")]);
    epub.contents(vec![nav("One", "a.xhtml"), nav("Two", "a.xhtml"), nav("Three", "a.xhtml")]);
    let ImportedBook { book, report, .. } = epub.import();
    assert!(book.contents.is_empty());
    assert_eq!(titles(&book), [None, None]);
    let is_damaged = |issue: &ImportIssue| issue.kind == IssueKind::Contents && issue.detail.contains("damaged");
    assert!(report.of(Severity::Warning).any(is_damaged));
}

#[test]
fn two_items_of_the_contents_can_share_the_start_of_a_file() {
    let mut epub = Epub::one("<p>Alpha.</p>");
    epub.contents(vec![nav("Part One", "a.xhtml"), nav("Chapter One", "a.xhtml")]);
    assert_eq!(labels(&epub.import().book.contents), ["Part One", "Chapter One"]);
}

#[test]
fn only_a_short_bold_first_paragraph_is_a_title() {
    let long = format!("<b>{}</b>", "Long ".repeat(20));
    for (paragraph, title) in [
        ("<b>PROLOGUE</b>", Some("PROLOGUE")),
        ("<b>Morning.</b>", None),
        ("<b>Bold</b> and not only.", None),
        ("\"No.\" she said.", None),
        (&long, None),
        ("<b>“No.”</b>", None),
        ("<b>Why?</b>", None),
        ("<b>(Stop!)</b>", None),
        ("<b>« Non ! »</b>", None),
        ("<b>« Non\u{A0}!\u{A0}»</b>", None),
    ] {
        let book = Epub::one(&format!("<p>{paragraph}</p><p>Text.</p>")).import().book;
        assert_eq!(titles(&book), [title], "{paragraph}");
    }
    let book = Epub::one("<p><b>Bold</b></p><h2>Heading</h2><p>Text.</p>").import().book;
    assert_eq!(titles(&book), [Some("Heading")]);
}

#[test]
fn the_ncx_is_read_when_there_is_no_navigation_document() {
    let mut epub = Epub::one(r#"<h1>A</h1><p id="x">Text.</p>"#);
    epub.ncx = Some(
        r#"<?xml version="1.0"?>
        <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1"><navMap>
        <navPoint id="p1"><navLabel><text>Part</text></navLabel><content src="a.xhtml"/>
        <navPoint id="p2"><navLabel><text>Inside</text></navLabel><content src="a.xhtml#x"/></navPoint></navPoint>
        </navMap></ncx>"#
            .into(),
    );
    let contents = epub.import().book.contents;
    assert_eq!(labels(&contents), ["Part"]);
    assert_eq!(labels(&contents[0].children), ["Inside"]);
    assert!(contents[0].children[0].target.as_ref().unwrap().anchor.is_some());
    // And when the navigation document is damaged.
    epub.nav = Some("<html><nav>".into());
    let ImportedBook { book, report, .. } = epub.import();
    assert_eq!(labels(&book.contents), ["Part"]);
    assert!(report.of(Severity::Warning).any(|issue| issue.kind == IssueKind::Contents));
}

#[test]
fn auxiliary_documents_stay_in_place_and_are_marked() {
    let mut epub =
        Epub::of(&[("a.xhtml", "<p>One.</p>"), ("notes.xhtml", "<p>Aside.</p>"), ("c.xhtml", "<p>Three.</p>")]);
    epub.items[1].linear = false;
    let book = epub.import().book;
    assert_eq!(texts(&book), ["One.", "Aside.", "Three."]);
    assert_eq!(book.chapters.iter().map(|chapter| chapter.is_primary).collect::<Vec<_>>(), [true, false, true]);
}

#[test]
fn items_under_a_group_without_a_link_split_their_file() {
    let part = r#"<p>Before the first entry.</p><h2 id="m">Morning</h2><p>Sun.</p><h2 id="e">Evening</h2><p>Moon.</p>"#;
    let mut epub = Epub::of(&[("cover.xhtml", "<p>Cover.</p>"), ("part.xhtml", part)]);
    epub.items[1].linear = false;
    epub.contents(vec![Nav("Part", None, vec![nav("Dawn", "part.xhtml#m"), nav("Dusk", "part.xhtml#e")])]);
    let book = epub.import().book;
    assert_eq!(texts(&book), ["Cover.", "Before the first entry.", "Morning\nSun.", "Evening\nMoon."]);
    assert_eq!(titles(&book), [None, None, Some("Dawn"), Some("Dusk")]);
    assert_eq!(ids(&book), ["c1", "c2", "c2-2", "c2-3"]);
    assert_eq!(book.chapters.iter().map(|c| c.is_primary).collect::<Vec<_>>(), [true, false, false, false]);
    assert_eq!(book.contents[0].target, None);
    assert_eq!(book.contents[0].children.iter().map(chapter_of).collect::<Vec<_>>(), ["c2-2", "c2-3"]);
    // The path alone leads to the start of the document only.
    let plain = book.source_references.iter().filter(|r| r.path.ends_with("part.xhtml") && r.fragment.is_none());
    assert_eq!(plain.map(|r| r.chapter.as_str()).collect::<Vec<_>>(), ["c2"]);
}

#[test]
fn sections_under_a_linked_item_do_not_split_its_chapter() {
    let mut epub = Epub::of(&[
        (
            "a.xhtml",
            r#"<h1 id="one">One</h1><h2 id="s1">First</h2><h2 id="s2">Second</h2><h1 id="two">Two</h1><p>End.</p>"#,
        ),
        ("b.xhtml", r#"<h1>Three</h1><h2 id="s1">Third</h2><h2 id="s2">Fourth</h2>"#),
    ]);
    epub.contents(vec![
        Nav("One", Some("a.xhtml#one"), vec![nav("First", "a.xhtml#s1"), nav("Second", "a.xhtml#s2")]),
        nav("Two", "a.xhtml#two"),
        Nav("Three", Some("b.xhtml"), vec![nav("Third", "b.xhtml#s1"), nav("Fourth", "b.xhtml#s2")]),
    ]);
    let book = epub.import().book;
    assert_eq!(texts(&book), ["One\nFirst\nSecond", "Two\nEnd.", "Three\nThird\nFourth"]);
    assert_eq!(titles(&book), [Some("One"), Some("Two"), Some("Three")]);
    assert_eq!(book.contents[0].children.iter().map(chapter_of).collect::<Vec<_>>(), ["c1", "c1"]);
}

#[test]
fn items_at_one_place_do_not_split_a_file() {
    let mut epub = Epub::of(&[
        ("a.xhtml", r#"<p>1</p><h1 id="t">Title</h1>"#),
        ("b.xhtml", r#"<div id="part"><h1 id="ch">Two</h1></div><p>Text.</p>"#),
    ]);
    epub.contents(vec![nav("One", "a.xhtml#t"), nav("Part", "b.xhtml#part"), nav("Two", "b.xhtml#ch")]);
    assert_eq!(ids(&epub.import().book), ["c1", "c2"]);
}

#[test]
fn nested_contents_keep_their_shape() {
    let mut epub = Epub::of(&[("a.xhtml", "<h1>a</h1>"), ("b.xhtml", "<h1>b</h1>"), ("c.xhtml", "<h1>c</h1>")]);
    let a = Nav("A", Some("a.xhtml"), vec![nav("A deep", "a.xhtml")]);
    epub.contents(vec![Nav("Part I", None, vec![a, nav("B", "b.xhtml")]), nav("C", "c.xhtml")]);
    let contents = epub.import().book.contents;
    assert_eq!(labels(&contents), ["Part I", "C"]);
    assert_eq!(labels(&contents[0].children), ["A", "B"]);
    let deep = &contents[0].children[0].children[0];
    assert_eq!(deep.label, "A deep");
    assert_eq!(deep.target, Some(ContentsTarget { chapter: "c1".into(), anchor: None }));
}

#[test]
fn missing_and_repeated_anchors_are_repaired_and_reported() {
    let mut epub = Epub::one(
        r##"<h1 id="same">One</h1><p id="same">Two</p><p><a href="#gone">dead</a> <a href="#same">live</a></p>"##,
    );
    epub.contents(vec![nav("Gone", "a.xhtml#nowhere"), nav("Same", "a.xhtml#same")]);
    let ImportedBook { book, report, .. } = epub.import();
    assert_eq!(book.contents[0].target, Some(ContentsTarget { chapter: "c1".into(), anchor: None }));
    // The first element with a repeated id owns it.
    let same = book.contents[1].target.as_ref().unwrap().anchor.as_ref().unwrap();
    assert_eq!(book.chapters[0].document.projection().anchors()[same], 0);
    let mut warnings = report.of(Severity::Warning);
    assert!(warnings.any(|issue| issue.kind == IssueKind::DuplicateAnchor && issue.detail == "same"));
    assert!(warnings.any(|issue| issue.kind == IssueKind::MissingAnchor));
}

#[test]
fn a_chapter_of_one_image_has_no_text_and_keeps_its_resource() {
    let mut epub = Epub::of(&[
        ("plate.xhtml", r#"<div><img src="pic.png" alt="A plate"/></div>"#),
        (
            "svg.xhtml",
            r#"<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="pic.png"/></svg>"#,
        ),
        ("after.xhtml", "<p>After.</p>"),
    ]);
    epub.image("pic.png", &[1, 2, 3, 4, 5]);
    let book = epub.import().book;
    assert_eq!(texts(&book), ["", "", "After."]);
    let [resource] = &book.resources[..] else { panic!() };
    assert_eq!(resource.media_type, "image/png");
    assert_eq!(resource.hash, crate::projection::sha256_hex(&[1, 2, 3, 4, 5]));
    assert_eq!(book.chapters[0].document.blocks, [image(&resource.id, Some("A plate"))]);
    assert_eq!(book.chapters[1].document.blocks, [image(&resource.id, None)]);
}

#[test]
fn a_missing_image_keeps_its_description_and_is_reported() {
    let ImportedBook { book, report, .. } = Epub::one(r#"<p>Text.</p><img src="lost.png" alt="Lost"/>"#).import();
    assert_eq!(book.chapters[0].document.blocks[1], image("r1", Some("Lost")));
    assert!(book.resources.is_empty());
    assert!(report.issues.iter().any(|issue| issue.kind == IssueKind::MissingResource));
}

#[test]
fn an_image_in_the_spine_is_a_chapter() {
    let mut epub = Epub::new();
    epub.item("cover.jpg", "image/jpeg", vec![9, 9, 9]);
    epub.chapter("a.xhtml", "<p>Text.</p>");
    let book = epub.import().book;
    assert_eq!(book.chapters.len(), 2);
    assert_eq!(book.resources[0].media_type, "image/jpeg");
}

#[test]
fn the_cover_is_found() {
    let mut epub = Epub::one("<p>Text.</p>");
    epub.image("cover.png", &[7, 7]);
    epub.metadata = r#"<meta name="cover" content="cover-png"/>"#.into();
    let book = epub.import().book;
    assert_eq!(book.cover.as_ref(), Some(&book.resources[0].id));
    assert_eq!(book.resources[0].path, "OEBPS/cover.png");
}

#[test]
fn a_document_that_is_twice_in_the_spine_is_kept_once() {
    let mut epub = Epub::one("<p>Once.</p>");
    epub.items.push(epub.items[0].clone());
    let ImportedBook { book, report, .. } = epub.import();
    assert_eq!(book.chapters.len(), 1);
    assert!(report.of(Severity::Warning).any(|issue| issue.kind == IssueKind::Spine));
}

#[test]
fn a_line_break_in_a_heading_is_a_space_in_the_title() {
    let book = Epub::one("<h1>Chapter 1<br/>The Beginning</h1>").import().book;
    assert_eq!(titles(&book), [Some("Chapter 1 The Beginning")]);
}

#[test]
fn text_beside_an_image_in_svg_stays() {
    let mut epub = Epub::one(r#"<svg><desc>x</desc><g><image href="i.png"/></g><text>Caption</text></svg>"#);
    epub.image("i.png", &[1]);
    let book = epub.build().import().unwrap().book;
    assert_eq!(book.chapters[0].document.blocks, [image("r1", None), para("Caption")]);
}
