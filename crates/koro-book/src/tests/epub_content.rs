use super::epub_builder::*;
use super::fixtures::*;
use crate::*;

fn text_of(body: &str) -> String {
    texts(&Epub::one(body).import().book).remove(0)
}

fn document_of(epub: &Epub) -> ChapterDocument {
    epub.import().book.chapters.remove(0).document
}

/// Path, line, column and message of what stopped the import.
fn failure(epub: &Epub) -> (String, u32, u32, String) {
    match epub.build().import() {
        Err(ImportError::UnparsableXml { path, line, column, message }) => (path, line, column, message),
        Err(other) => panic!("{other}"),
        Ok(_) => panic!("imported"),
    }
}

fn with_doctype(doctype: &str, body: &str) -> String {
    format!(
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n{doctype}\n<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>t</title></head><body>\n{body}</body></html>"
    )
}

const XHTML_11: &str =
    r#"<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.1//EN" "http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd">"#;

#[test]
fn references_are_decoded_once_and_text_is_literal() {
    assert_eq!(text_of("<p>&amp;amp; &lt;b&gt; &#169; &#x1F600; caf&#233;</p>"), "&amp; <b> © 😀 café");
    assert_eq!(text_of("<p>R&amp;D &amp;bogus; &#38;x;</p>"), "R&D &bogus; &x;");
}

#[test]
fn a_malformed_document_names_its_file() {
    let epub = Epub::of(&[("a.xhtml", "<p>fine</p>"), ("b.xhtml", "<p>unclosed<div></p>")]);
    assert_eq!(failure(&epub).0, "OEBPS/b.xhtml");
}

#[test]
fn no_break_spaces_stay_and_soft_hyphens_go() {
    let body = "<h1>Ti\u{AD}tle</h1><p>10\u{A0}km   con\u{AD}sti\u{AD}tu\u{AD}tion\n\t next</p>";
    let ImportedBook { book, report, .. } = Epub::one(body).import();
    assert_eq!(texts(&book), ["Title\n10\u{A0}km constitution next"]);
    assert_eq!(titles(&book), [Some("Title")]);
    let removed = report.issues.iter().find(|issue| issue.kind == IssueKind::SoftHyphen).unwrap();
    assert_eq!((removed.severity, removed.count), (Severity::Note, 4));
}

#[test]
fn named_characters_of_xhtml_are_known() {
    let body = "<p>one&nbsp;two &mdash; caf&eacute; &hellip; &copy; &amp;amp; &alpha;&lt;</p><!-- &nbsp; --><![CDATA[&nbsp;]]>";
    for doctype in [XHTML_11, "", "<!DOCTYPE html>", r#"<!DOCTYPE html [ <!-- <!ENTITY c "x"> --> ]>"#] {
        let mut epub = Epub::new();
        epub.raw("a.xhtml", with_doctype(doctype, body).into_bytes());
        let book = epub.build().import().unwrap().book;
        assert_eq!(texts(&book), ["one\u{A0}two — café … © &amp; α<\n&nbsp;"], "{doctype}");
    }
}

#[test]
fn a_document_with_entities_of_its_own_is_refused() {
    let mut epub = Epub::new();
    epub.raw("a.xhtml", with_doctype(r#"<!DOCTYPE html [ <!ENTITY mine "own"> ]>"#, "<p>&mine;</p>").into_bytes());
    assert_eq!(failure(&epub).0, "OEBPS/a.xhtml");
}

#[test]
fn an_unknown_name_is_an_error_with_its_place() {
    let epub = Epub::of(&[("a.xhtml", "<p>fine</p>"), ("b.xhtml", "<p>one&notanentity;two</p>")]);
    assert_eq!(failure(&epub).0, "OEBPS/b.xhtml");
    let mut epub = Epub::new();
    epub.raw("a.xhtml", with_doctype(XHTML_11, "<p>a&nbsp;b&bogus;c</p>").into_bytes());
    let (path, line, column, message) = failure(&epub);
    assert_eq!((path.as_str(), line, column), ("OEBPS/a.xhtml", 4, 12));
    assert!(message.contains("&bogus;"));
}

#[test]
fn a_document_can_be_in_another_encoding() {
    let source = with_doctype(XHTML_11, "<p>a&nbsp;é</p>");
    let utf16 = source.replace("utf-8", "UTF-16");
    let little = utf16.encode_utf16().flat_map(u16::to_le_bytes);
    let marked = [0xFF, 0xFE].into_iter().chain(little.clone()).collect();
    let big = utf16.encode_utf16().flat_map(u16::to_be_bytes).collect();
    let latin = source.replace("utf-8", "ISO-8859-1").chars().map(|c| c as u8).collect();
    for data in [source.clone().into_bytes(), little.collect(), marked, big, latin] {
        let mut epub = Epub::new();
        epub.raw("a.xhtml", data);
        assert_eq!(texts(&epub.import().book), ["a\u{A0}é"]);
    }
    let mut epub = Epub::new();
    epub.raw("a.xhtml", source.replace("utf-8", "klingon").into_bytes());
    assert!(failure(&epub).3.contains("klingon"));
}

#[test]
fn white_space_of_the_source_collapses_and_breaks_stay() {
    let body =
        "<div>  loose text <p>  Hello,\n   <em>big</em>   world.  <br/>  Next line <br/></p>   more loose  </div>";
    let document = document_of(&Epub::one(body));
    assert_eq!(document.projection().text(), "loose text\nHello, big world.\nNext line\nmore loose");
    assert_eq!(document.blocks.len(), 3);
}

#[test]
fn hidden_text_is_left_out_and_reported() {
    let ImportedBook { book, report, .. } = Epub::one(
        r#"<p>Seen.</p><p hidden="">Secret one.</p><div style="color: red; Display : None"><p>Secret two.</p></div>
        <p>Also <span style="visibility:hidden">invisible</span>seen.</p>"#,
    )
    .import();
    assert_eq!(texts(&book), ["Seen.\nAlso seen."]);
    let hidden = report.issues.iter().find(|issue| issue.kind == IssueKind::HiddenText).unwrap();
    assert_eq!(hidden.count, "Secret one.Secret two.invisible".len());
}

#[test]
fn anchors_are_ascii_and_the_fragments_of_the_source_are_kept() {
    let book = Epub::one(
        r##"<p>Text <a id="глава-1"/>middle <span id="Ünï"></span>end.</p>
        <h2 id="é">Title</h2>
        <p><a href="#%D0%B3%D0%BB%D0%B0%D0%B2%D0%B0-1">back</a></p>"##,
    )
    .import()
    .book;
    let document = &book.chapters[0].document;
    let projection = document.projection();
    assert_eq!(projection.anchors().len(), 3);
    assert!(projection.anchors().keys().all(|id| id.is_ascii()));
    let fragments: Vec<_> = book.source_references.iter().filter_map(|r| r.fragment.as_deref()).collect();
    assert_eq!(fragments, ["глава-1", "Ünï", "é"]);
    let first = anchor_of(&book, "глава-1");
    assert_eq!(projection.anchors()[&first], 5);
    assert_eq!(inlines(&document.blocks[2]), [link(LinkTarget::Anchor(first), "back")]);
}

/// One letter with an accent, or a letter and an accent: the same name.
#[test]
fn a_fragment_and_its_id_can_differ_in_unicode_form() {
    let book = Epub::one("<p id=\"caf\u{E9}\">A <a href=\"#cafe\u{301}\">b</a></p>").import().book;
    let target = LinkTarget::Anchor(anchor_of(&book, "caf\u{E9}"));
    assert_eq!(inlines(&book.chapters[0].document.blocks[0])[1], link(target, "b"));
}

#[test]
fn ids_of_empty_elements_lead_to_the_next_block() {
    let book = Epub::one(
        r#"<p>One.</p><div id="wrap"><a id="page2"/><span id="page2b"/></div><p><a id="only"/></p><p>Two.</p>"#,
    )
    .import()
    .book;
    let projection = book.chapters[0].document.projection();
    assert_eq!(projection.text(), "One.\nTwo.");
    for fragment in ["wrap", "page2", "page2b", "only"] {
        assert_eq!(projection.anchors()[&anchor_of(&book, fragment)], 5);
    }
}

#[test]
fn lists_have_their_style_and_start() {
    let document = document_of(&Epub::one(
        r#"<ol type="a" start="3"><li>first</li><li>second<ol type="I"><li>deep</li></ol></li></ol>
        <ul><li>bullet</li></ul>"#,
    ));
    assert_eq!(document.projection().text(), "c. first\nd. second\nI. deep\nbullet");
    let Content::List(list) = &document.blocks[0].content else { panic!() };
    assert_eq!((list.ordered, list.start, list.style), (true, Some(3), ListStyle::LowerAlpha));
    let too_large = r#"<ol start="9223372036854775807"><li>first</li><li>second</li></ol>"#;
    assert_eq!(text_of(too_large), "1. first\n2. second");
}

#[test]
fn a_book_without_a_title_takes_the_name_of_the_file() {
    let mut epub = Epub::one("<p>Text.</p>");
    epub.title = None;
    let built = epub.build();
    assert_eq!(built.import().unwrap().book.metadata.title, "book");
    let options = ImportOptions { file_name: Some("My Novel 1.5.epub".into()), ..ImportOptions::default() };
    let named = import_epub(&built.path, options, &mut |_| std::ops::ControlFlow::Continue(())).unwrap();
    assert_eq!(named.book.metadata.title, "My Novel 1.5");
}

#[test]
fn runs_are_split_where_their_marks_change() {
    let document = document_of(&Epub::one("<p>a <em>b <strong>c</strong></em> <b>d</b> e</p>"));
    let expected = [t("a "), marked("b ", "e"), marked("c", "es"), t(" "), marked("d", "s"), t(" e")];
    assert_eq!(inlines(&document.blocks[0]), expected);
}

#[test]
fn quotations_and_scene_breaks_are_blocks() {
    let document = document_of(&Epub::one("<p>One.</p><hr/><blockquote><p>Quoted.</p></blockquote><h3>Head</h3>"));
    let expected = [para("One."), Content::SceneBreak.into(), quotation(vec![para("Quoted.")]), heading(3, "Head")];
    assert_eq!(document.blocks, expected);
}

#[test]
fn a_language_is_kept_where_it_changes() {
    let mut epub = Epub::new();
    let body = r#"<p>Plain <span lang="fr">bonjour</span>.</p><div lang="de"><p>Hallo</p></div>"#;
    epub.raw("a.xhtml", xhtml(body, Some("en")).into_bytes());
    let document = document_of(&epub);
    assert_eq!(document.language.as_deref(), Some("en"));
    assert_eq!(document.blocks[0].language, None);
    assert_eq!(inlines(&document.blocks[0])[1], in_language(t("bonjour"), "fr"));
    assert_eq!(document.blocks[1].language.as_deref(), Some("de"));
}

#[test]
fn what_has_no_place_becomes_readable_text_and_is_reported() {
    let ImportedBook { book, report, .. } = Epub::one(
        "<table><tr><th>Head</th><td>Cell<sup>2</sup></td></tr></table>
        <pre>line one\n  line two</pre><p>H<sub>2</sub>O <code>x</code></p>",
    )
    .import();
    assert_eq!(texts(&book), ["Head\nCell2\nline one\n  line two\nH2O x"]);
    for lost in ["table", "sup", "sub", "code", "pre"] {
        assert!(report.of(Severity::Loss).any(|issue| issue.detail == lost), "{lost}");
    }
}

#[test]
fn the_body_has_a_language_and_can_be_hidden() {
    let document = |html: &str| {
        let mut epub = Epub::new();
        epub.raw("a.xhtml", html.as_bytes().into());
        epub.import()
    };
    let german = document(r#"<html lang="en"><body lang="de"><p>Hallo <i lang="en">you</i></p></body></html>"#).book;
    assert_eq!(german.chapters[0].document.language.as_deref(), Some("de"));
    let expected = [t("Hallo "), in_language(marked("you", "e"), "en")];
    assert_eq!(inlines(&german.chapters[0].document.blocks[0]), expected);

    let hidden = document(r#"<html><body style="display:none"><p id="p">Text</p></body></html>"#);
    assert_eq!(texts(&hidden.book), [""]);
    assert_eq!(reference(&hidden.book, "p").anchor, None);
    assert!(hidden.report.of(Severity::Loss).any(|issue| issue.kind == IssueKind::HiddenText));
}

#[test]
fn the_language_of_the_first_words_is_not_that_of_the_block() {
    let document = document_of(&Epub::one(r#"<p><span lang="fr">Bonjour</span> world</p>"#));
    assert_eq!(document.blocks, [paragraph(vec![in_language(t("Bonjour"), "fr"), t(" world")])]);
}

#[test]
fn a_break_can_begin_a_text_and_have_an_id() {
    let book = Epub::one(r##"<p><br/>Hello<br id="line"/>World</p><br/><p><a href="#line">x</a></p>"##).import().book;
    let projection = book.chapters[0].document.projection();
    assert_eq!(projection.text(), "\nHello\nWorld\nx");
    assert_eq!(projection.anchors()[&anchor_of(&book, "line")], 6);
}

#[test]
fn a_break_after_an_image_only_ends_its_line() {
    let mut epub =
        Epub::one(r#"<p><img src="i.png"/> <br id="b"/>One</p><p><img src="i.png"/><br/><br/>Two</p><br/>Three"#);
    epub.image("i.png", &[1]);
    let book = epub.import().book;
    assert_eq!(texts(&book), ["One\n\nTwo\n\nThree"]);
    assert!(reference(&book, "b").anchor.is_some());
}
