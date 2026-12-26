//! Documents for the tests of the projection and the codec, and short ways to write them.

use crate::*;

pub fn run(text: &str) -> TextRun {
    TextRun { text: text.into(), ..TextRun::default() }
}

pub fn t(text: &str) -> Inline {
    Inline::Text(run(text))
}

/// `marks` holds `e` for emphasis and `s` for strong.
pub fn marked(text: &str, marks: &str) -> Inline {
    Inline::Text(TextRun { marks: Marks { emphasis: marks.contains('e'), strong: marks.contains('s') }, ..run(text) })
}

pub fn in_language(inline: Inline, language: &str) -> Inline {
    match inline {
        Inline::Text(run) => Inline::Text(TextRun { language: Some(language.into()), ..run }),
        other => other,
    }
}

pub fn paragraph(inlines: Vec<Inline>) -> Block {
    Content::Paragraph { inlines }.into()
}

pub fn para(text: &str) -> Block {
    paragraph(vec![t(text)])
}

pub fn heading(level: u8, text: &str) -> Block {
    Content::Heading { level, inlines: vec![t(text)] }.into()
}

pub fn quotation(blocks: Vec<Block>) -> Block {
    Content::Quotation { blocks }.into()
}

pub fn item(blocks: Vec<Block>) -> ListItem {
    ListItem { blocks, ..ListItem::default() }
}

pub fn list(ordered: bool, start: Option<i64>, style: ListStyle, items: Vec<ListItem>) -> Block {
    Content::List(List { ordered, start, style, items }).into()
}

pub fn numbered(start: Option<i64>, items: Vec<ListItem>) -> Block {
    list(true, start, ListStyle::Decimal, items)
}

pub fn bullets(items: Vec<ListItem>) -> Block {
    list(false, None, ListStyle::Decimal, items)
}

pub fn image(resource: &str, alt: Option<&str>) -> Block {
    Content::Image(Image { resource: resource.into(), alt: alt.map(Into::into) }).into()
}

pub fn at(anchor: &str, block: Block) -> Block {
    Block { anchor: Some(anchor.into()), ..block }
}

pub fn anchor(id: &str) -> Inline {
    Inline::Anchor(id.into())
}

pub fn local(label: &str, note: &str) -> Inline {
    Inline::NoteRef(NoteRef { label: label.into(), target: NoteTarget::Local(note.into()) })
}

pub fn qualified(label: &str, entry: &str, anchor: &str) -> Inline {
    let target = NoteTarget::Qualified { entry: entry.into(), anchor: anchor.into() };
    Inline::NoteRef(NoteRef { label: label.into(), target })
}

pub fn link(target: LinkTarget, text: &str) -> Inline {
    Inline::Link(Link { target, runs: vec![run(text)] })
}

pub fn entry(entry: &str, anchor: Option<&str>) -> LinkTarget {
    LinkTarget::Entry { entry: entry.into(), anchor: anchor.map(Into::into) }
}

pub fn external(url: &str) -> LinkTarget {
    LinkTarget::External { url: url.into() }
}

pub fn document(blocks: Vec<Block>) -> ChapterDocument {
    ChapterDocument::new(blocks)
}

pub fn with_notes(blocks: Vec<Block>, notes: Vec<(&str, Vec<Block>)>) -> ChapterDocument {
    let notes = notes.into_iter().map(|(id, blocks)| (id.into(), blocks)).collect();
    ChapterDocument { notes, ..document(blocks) }
}

pub fn dawn() -> ChapterDocument {
    let greeting = in_language(marked("Bonjour", "e"), "fr");
    let blocks = vec![at("opening", heading(1, "Dawn")), paragraph(vec![t("🌅 "), greeting, t("!"), local("¹", "n1")])];
    ChapterDocument { language: Some("en".into()), ..with_notes(blocks, vec![("n1", vec![para("A greeting.")])]) }
}

pub const DAWN_JSON: &str = r#"{
  "version": 1,
  "language": "en",
  "blocks": [
    { "kind": "heading", "level": 1, "anchor": "opening", "inlines": [{ "text": "Dawn" }] },
    {
      "kind": "paragraph",
      "inlines": [
        { "text": "🌅 " },
        { "text": "Bonjour", "language": "fr", "marks": ["emphasis"] },
        { "text": "!" },
        { "kind": "noteRef", "label": "¹", "target": "n1" }
      ]
    }
  ],
  "notes": { "n1": [{ "kind": "paragraph", "inlines": [{ "text": "A greeting." }] }] }
}"#;

pub fn surrogate_pairs() -> ChapterDocument {
    document(vec![paragraph(vec![t("a😀"), t("𝒳"), t("🇺🇦"), t("👨‍👩‍👧")]), para("x😀y")])
}

/// Combining marks stay separate scalars in separate runs, and are never composed.
pub fn combining() -> ChapterDocument {
    document(vec![paragraph(vec![t("e"), t("\u{301}"), t(" "), t("n\u{303}")]), para("\u{E9}")])
}

pub fn rtl() -> ChapterDocument {
    let inside = in_language(marked("שלום", "s"), "he");
    document(vec![at("he", para("שלום עולם")), para("مرحبا"), paragraph(vec![t("abc "), inside, t(" def")])])
}

pub fn whitespace() -> ChapterDocument {
    let first = paragraph(vec![t("  lead"), t(" \t"), t("x"), t("  ")]);
    document(vec![first, para("\u{A0}nb\u{AD}sp\u{200B}"), para("a\r\nb")])
}

pub fn empty_blocks() -> ChapterDocument {
    let heading = Content::Heading { level: 2, inlines: vec![] }.into();
    document(vec![para("A"), paragraph(vec![]), para(""), para("B"), heading])
}

pub fn ordered_from_three() -> ChapterDocument {
    let second = ListItem { anchor: Some("second".into()), ..item(vec![para("y")]) };
    document(vec![para("Intro"), numbered(Some(3), vec![item(vec![para("x")]), second, item(vec![para("z")])])])
}

pub fn two_digit_numbers() -> ChapterDocument {
    document(vec![numbered(Some(9), ["a", "b", "c"].map(|text| item(vec![para(text)])).into())])
}

pub fn unordered_list() -> ChapterDocument {
    document(vec![bullets(vec![item(vec![para("a")]), item(vec![para("b")])])])
}

pub fn nested_lists() -> ChapterDocument {
    let inner = numbered(None, vec![item(vec![para("a")]), item(vec![para("b")])]);
    let plain = bullets(vec![item(vec![para("u")])]);
    document(vec![numbered(None, vec![item(vec![para("one"), inner]), item(vec![para("two"), plain])])])
}

/// An item whose first text block sits in a nested list: both labels lead that block.
pub fn stacked_labels() -> ChapterDocument {
    document(vec![numbered(Some(5), vec![item(vec![numbered(None, vec![item(vec![para("x")])])])])])
}

pub fn item_without_text() -> ChapterDocument {
    document(vec![numbered(None, vec![item(vec![para("a")]), item(vec![]), item(vec![para("c")])])])
}

pub fn repeated_note_refs() -> ChapterDocument {
    let text = paragraph(vec![
        t("Text"),
        local("¹", "n1"),
        t(" and again"),
        local("¹", "n1"),
        t(" then "),
        qualified("[2]", "notes", "fn2"),
        t("."),
        local("²", "n2"),
    ]);
    let second = vec![para("one"), at("n2b", para("two"))];
    with_notes(vec![text], vec![("n1", vec![para("First note.")]), ("n2", second)])
}

pub fn image_only() -> ChapterDocument {
    document(vec![at("map", image("img1", Some("A map")))])
}

pub fn objects_between_text() -> ChapterDocument {
    let picture = at("pic", image("img1", Some("Not in the text")));
    let scene = at("sb", Content::SceneBreak.into());
    document(vec![para("A"), picture, at("b", para("B")), scene, para("C")])
}

pub fn quotations() -> ChapterDocument {
    let full = at("q", quotation(vec![para("q1"), para("q2")]));
    document(vec![heading(1, "Title"), full, quotation(vec![]), para("end")])
}

pub fn link_and_break() -> ChapterDocument {
    let Inline::Text(strong) = marked("site", "s") else { unreachable!() };
    let site = Link { target: external("https://example.com/a/b"), runs: vec![strong, run(" now")] };
    document(vec![paragraph(vec![t("Go to "), Inline::Link(site), Inline::HardBreak, t("x")]), para("next")])
}

pub fn inline_anchors() -> ChapterDocument {
    document(vec![
        at("p", paragraph(vec![t("Go "), anchor("mid"), t("on")])),
        at("q", quotation(vec![paragraph(vec![anchor("q"), t("quoted")])])),
        paragraph(vec![anchor("p"), anchor("tail")]),
    ])
}

pub fn list_styles() -> ChapterDocument {
    let items = |texts: &[&str]| texts.iter().map(|text| item(vec![para(text)])).collect();
    document(vec![
        list(true, None, ListStyle::LowerAlpha, items(&["x", "y"])),
        list(true, Some(4), ListStyle::UpperRoman, items(&["x", "y", "z"])),
    ])
}

pub fn all() -> Vec<ChapterDocument> {
    vec![
        dawn(),
        surrogate_pairs(),
        combining(),
        rtl(),
        whitespace(),
        empty_blocks(),
        ordered_from_three(),
        two_digit_numbers(),
        unordered_list(),
        nested_lists(),
        stacked_labels(),
        item_without_text(),
        repeated_note_refs(),
        image_only(),
        objects_between_text(),
        quotations(),
        link_and_break(),
        inline_anchors(),
        list_styles(),
    ]
}
