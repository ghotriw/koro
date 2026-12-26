use super::epub_builder::inlines;
use super::fixtures::*;
use crate::*;

fn text(markdown: &str) -> String {
    markdown_document(markdown).projection().text().into()
}

#[test]
fn headings_lists_and_quotations_are_blocks() {
    let source = "# Title\n\nOne *two* **three**.\n\n> quoted\n\n---\n\n3. x\n4. y\n   - deep\n\nEnd";
    let deep = bullets(vec![item(vec![para("deep")])]);
    let expected = [
        heading(1, "Title"),
        paragraph(vec![t("One "), marked("two", "e"), t(" "), marked("three", "s"), t(".")]),
        quotation(vec![para("quoted")]),
        Content::SceneBreak.into(),
        numbered(Some(3), vec![item(vec![para("x")]), item(vec![para("y"), deep])]),
        para("End"),
    ];
    assert_eq!(markdown_document(source).blocks, expected);
    assert_eq!(text(source), "Title\nOne two three.\nquoted\n3. x\n4. y\ndeep\nEnd");
}

#[test]
fn a_lone_asterisk_is_a_scene_break() {
    assert_eq!(markdown_document("a\n\n*\n\nb").blocks, [para("a"), Content::SceneBreak.into(), para("b")]);
}

#[test]
fn a_single_line_break_stays() {
    assert_eq!(text("one\ntwo  \nthree\n\nfour"), "one\ntwo\nthree\nfour");
    assert_eq!(markdown_document("one\ntwo").blocks, [paragraph(vec![t("one"), Inline::HardBreak, t("two")])]);
}

#[test]
fn what_has_no_place_in_a_document_is_shown_line_by_line() {
    assert_eq!(text("```rust\nfn a() {\n\n    b\n}\n```\nafter"), "fn a() {\n\n    b\n}\nafter");
    assert_eq!(text("| a | b |\n|---|---|\n| 1 | 2 |"), "| a | b |\n|---|---|\n| 1 | 2 |");
    assert_eq!(text("<div>\nhtml <b>x</b>\n</div>"), "<div>\nhtml <b>x</b>\n</div>");
    assert_eq!(text("a <i>b</i> `c` ![picture](x.png) ~~gone~~"), "a <i>b</i> c picture gone");
}

#[test]
fn links_lead_out_of_the_book_only() {
    let document =
        markdown_document("[a **b**](https://x.y) <https://z.w> <me@x.y> [c](other.md) [d](#e) [f](javascript:g)");
    let Inline::Text(strong) = marked("b", "s") else { unreachable!() };
    let expected = [
        Inline::Link(Link { target: external("https://x.y"), runs: vec![run("a "), strong] }),
        t(" "),
        link(external("https://z.w"), "https://z.w"),
        t(" "),
        link(external("mailto:me@x.y"), "me@x.y"),
        t(" c d f"),
    ];
    assert_eq!(inlines(&document.blocks[0]), expected);
}

#[test]
fn a_link_over_two_lines_is_two() {
    let document = markdown_document("[a\nb](https://x.y)");
    let target = || external("https://x.y");
    assert_eq!(inlines(&document.blocks[0]), [link(target(), "a"), Inline::HardBreak, link(target(), "b")]);
}

/// To Markdown these lines define links and are not shown.
#[test]
fn what_someone_says_is_no_definition_of_a_link() {
    let source = "[Anna]: Yes\n[Ben]: No\n[Anna]: Yes\n\n[Ben]:\nMaybe\n\n> [Anna]: Quoted";
    assert_eq!(text(source), "[Anna]: Yes\n[Ben]: No\n[Anna]: Yes\n[Ben]:\nMaybe\n[Anna]: Quoted");
    assert_eq!(text("[two\nlines]: Yes"), "[two\nlines]: Yes");
    // A real one works, and code has no backslash that was not there.
    let source = "See [page][1].\n\n[1]: https://x.y\n\n[Anna]: Yes\n\n```\n[Anna]: Code\n```";
    let document = markdown_document(source);
    assert_eq!(document.projection().text(), "See page.\n[Anna]: Yes\n[Anna]: Code");
    assert_eq!(inlines(&document.blocks[0])[1], link(external("https://x.y"), "page"));
}

#[test]
fn nothing_of_a_plain_text_is_lost() {
    let source =
        "- Hello, - she said.\n* * *\n1984. A year.\n\n    Indented & <3 \\ 100% #tag _a_b_ [x] {y} $1$\n=\n+1";
    let shown = text(source);
    for word in ["Hello, - she said.", "1984. A year.", "Indented & <3 \\ 100% #tag _a_b_ [x] {y} $1$"] {
        assert!(shown.contains(word), "{word} in {shown}");
    }
}

#[test]
fn a_deep_quotation_can_be_written_and_read() {
    let work = || {
        let document = markdown_document(&format!("{} deep", ">".repeat(5_000)));
        assert_eq!(document.projection().text(), "deep");
        assert_eq!(ChapterDocument::from_json(&document.to_json()).unwrap(), document);
        let lists = markdown_document(&"- ".repeat(2_000).replacen("- ", "- a\n- ", 1));
        ChapterDocument::from_json(&lists.to_json()).unwrap();
    };
    std::thread::Builder::new().stack_size(512 << 10).spawn(work).unwrap().join().unwrap();
}

#[test]
fn a_change_of_marks_keeps_the_identity_of_the_text() {
    let identity = |source| markdown_document(source).projection().identity();
    assert_eq!(identity("one two"), identity("one **two**"));
    assert_eq!(identity("one two"), identity("one [two](https://x.y)"));
    assert_ne!(identity("one two"), identity("one three"));
    assert_ne!(identity("1. one"), identity("2. one"));
}

/// The parser is not ours. When a new version of it gives another hash here, stored places, timings and audio of texts
/// like this one are lost: that is a change of `PROJECTION_VERSION`.
#[test]
fn known_texts_keep_their_hashes() {
    let texts = [
        "**bold** and *italic* and ***both***",
        "📖 **мир**\n𝄞 e\u{301} *e\u{301}* 👨‍👩‍👧",
        "**مرحبا** بالعالم\nשלום *עולם*",
        "line one\n\nline *two*\n  indented  \nnext\\\nlast",
        "\\*escaped\\* `code` [link](https://example.com) &amp; &copy;",
        "**unclosed and [broken",
        "~~struck~~ ^super^ _under_ snake_case 2*3*4",
        "# One\n## Two ##\nThree\n===\nFour\n---",
        "- a\n- b\n\n  c\n1) d\n2) e",
        "> q\nlazy\n\n```\ncode\n\nmore\n```\n\n    old code",
        "| a | b |\n|---|---|\n| 1 | 2 |",
        "<p>html</p>\n\n<!-- comment -->\n\ntext<br>text",
        "[Anna]: Yes\n[1]: https://x.y\n\n[a][1]",
        "\"quotes\" -- dashes... 'single'",
    ];
    let hashes: String =
        texts.iter().map(|source| markdown_document(source).projection().text_hash()[..16].to_owned() + "\n").collect();
    assert_eq!(hashes, include_str!("markdown_hashes.txt"));
}

#[test]
fn text_at_the_deepest_level_stays() {
    for depth in 95..105 {
        for (item, shown) in [("- deep", "deep"), ("1. deep", "deep"), ("> deep", "deep")] {
            let text = text(&("> ".repeat(depth) + item));
            assert!(text.ends_with(shown), "{depth} {item}: {text}");
        }
    }
}

#[test]
fn a_backslash_is_never_shown() {
    let html = "[Ben]: No\n\n<div>\n[Anna]: Yes\n</div>\n\na <!-- b\n[Anna]: c --> d";
    assert_eq!(text(html), "[Ben]: No\n<div>\n[Anna]: Yes\n</div>\na <!-- b\n[Anna]: c --> d");
}

#[test]
fn links_beside_a_false_definition_work() {
    let document =
        markdown_document("[Ben]: No\n\n[page](https://x.y) by [Anna]: hi\n\nSee [it][1].\n\n[1]:\nhttps://z.w");
    assert_eq!(document.projection().text(), "[Ben]: No\npage by [Anna]: hi\nSee it.");
    assert_eq!(inlines(&document.blocks[1])[0], link(external("https://x.y"), "page"));
    assert_eq!(inlines(&document.blocks[2])[1], link(external("https://z.w"), "it"));
}

#[test]
fn a_line_with_only_a_number_or_a_hash_stays() {
    assert_eq!(text("1.\n\nIt was dark.\n\n2.\n\nIt was light."), "1. \nIt was dark.\n2. \nIt was light.");
    assert_eq!(text("Chapter\n\n#\n\nx"), "Chapter\n#\nx");
}

#[test]
fn a_definition_that_no_link_uses_is_text() {
    let source = "[Anna]: https://example.com\n\n[Anna]: Yes\n\nHello";
    assert_eq!(text(source), "[Anna]: https://example.com\n[Anna]: Yes\nHello");
    // The first one works, the second would vanish.
    let source = "[See  it][] and [IT]\n\n[it]: https://a.b\n[see it]: https://c.d\n[it]: https://e.f";
    let document = markdown_document(source);
    assert_eq!(document.projection().text(), "See  it and IT\n[it]: https://e.f");
    assert_eq!(document.targets().len(), 2);
}

#[test]
fn code_over_several_lines_keeps_them() {
    assert_eq!(text("a `one\ntwo` b"), "a one\ntwo b");
    assert_eq!(text("> ``x ` y\n>   z``"), "x ` y\n  z");
    assert_eq!(text("`\none\n`"), "one");
    assert_eq!(text("` a\nb `"), "a\nb");
}

#[test]
fn a_definition_works_right_after_what_someone_says() {
    for (source, shown) in [
        ("See [page][1].\n\n[Anna]: Yes\n[1]: https://x.y\n[Ben]: No", "See page.\n[Anna]: Yes\n[Ben]: No"),
        ("> See [page][1].\n>\n> [Anna]: Yes\n> [1]: https://x.y", "See page.\n[Anna]: Yes"),
        ("See [page][1].\n\n[Anna]:\nYes\n[1]: https://x.y\nend", "See page.\n[Anna]:\nYes\nend"),
    ] {
        let document = markdown_document(source);
        assert_eq!(document.projection().text(), shown);
        assert_eq!(document.targets(), [Target::Link(&external("https://x.y"))]);
    }
}
