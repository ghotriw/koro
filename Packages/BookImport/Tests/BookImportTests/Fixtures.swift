import BookImport
import Testing

/// Builders that keep the fixtures readable.
func t(_ text: String, _ marks: Mark..., language: String? = nil) -> Inline {
    .text(TextRun(text, language: language, marks: Set(marks)))
}

func para(_ inlines: Inline..., anchor: AnchorID? = nil) -> Block {
    Block(anchor: anchor, content: .paragraph(inlines: inlines))
}

func para(_ text: String, anchor: AnchorID? = nil) -> Block {
    Block(anchor: anchor, content: .paragraph(inlines: [t(text)]))
}

func heading(_ level: Int, _ text: String, anchor: AnchorID? = nil) -> Block {
    Block(anchor: anchor, content: .heading(level: level, inlines: [t(text)]))
}

func list(ordered: Bool, start: Int? = nil, style: ListStyle = .decimal, _ items: ListItem...) -> Block {
    Block(content: .list(List(ordered: ordered, start: start, style: style, items: items)))
}

func item(_ blocks: Block..., anchor: AnchorID? = nil) -> ListItem {
    ListItem(anchor: anchor, blocks: blocks)
}

func quotation(_ blocks: Block..., anchor: AnchorID? = nil) -> Block {
    Block(anchor: anchor, content: .quotation(blocks: blocks))
}

func noteRef(_ label: String, _ target: NoteTarget) -> Inline {
    .noteRef(NoteRef(label: label, target: target))
}

struct NamedDocument: Sendable, CustomTestStringConvertible {
    let name: String
    let document: ChapterDocument
    var testDescription: String { name }
}

/// The documents of the specification's fixture list. Expectations live next to the tests, written by hand.
enum Fixtures {
    /// The example of docs/books-data-model.md#chapter-document-v1.
    static let dawn = ChapterDocument(
        language: "en",
        blocks: [
            heading(1, "Dawn", anchor: "opening"),
            para(
                t("🌅 "), t("Bonjour", .emphasis, language: "fr"), t("!"),
                noteRef("¹", .local("n1"))),
        ],
        notes: ["n1": [para("A greeting.")]])

    static let dawnJSON = """
        {
          "version": 1,
          "language": "en",
          "blocks": [
            {
              "kind": "heading",
              "level": 1,
              "anchor": "opening",
              "inlines": [{ "text": "Dawn" }]
            },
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
          "notes": {
            "n1": [
              { "kind": "paragraph", "inlines": [{ "text": "A greeting." }] }
            ]
          }
        }
        """

    static let surrogatePairs = ChapterDocument(blocks: [
        para(t("a😀"), t("𝒳"), t("🇺🇦"), t("👨‍👩‍👧")),
        para("x😀y"),
    ])

    /// Combining marks stay separate scalars in separate runs, and are never composed.
    static let combining = ChapterDocument(blocks: [
        para(t("e"), t("\u{301}"), t(" "), t("n\u{303}")),
        para("é"),
    ])

    static let rtl = ChapterDocument(
        language: "en",
        blocks: [
            para("שלום עולם", anchor: "he"),
            para("مرحبا"),
            para(t("abc "), t("שלום", .strong, language: "he"), t(" def")),
        ])

    static let whitespace = ChapterDocument(blocks: [
        para(t("  lead"), t(" \t"), t("x"), t("  ")),
        para("\u{00A0}nb\u{00AD}sp\u{200B}"),
        para("a\r\nb"),
    ])

    static let emptyBlocks = ChapterDocument(blocks: [
        para("A"),
        Block(content: .paragraph(inlines: [])),
        para(t("")),
        para("B"),
        Block(content: .heading(level: 2, inlines: [])),
    ])

    static let orderedFromThree = ChapterDocument(blocks: [
        para("Intro"),
        list(ordered: true, start: 3, item(para("x")), item(para("y"), anchor: "second"), item(para("z"))),
    ])

    static let twoDigitNumbers = ChapterDocument(blocks: [
        list(ordered: true, start: 9, item(para("a")), item(para("b")), item(para("c")))
    ])

    static let unorderedList = ChapterDocument(blocks: [
        list(ordered: false, item(para("a")), item(para("b")))
    ])

    static let nestedLists = ChapterDocument(blocks: [
        list(
            ordered: true,
            item(
                para("one"),
                list(ordered: true, item(para("a")), item(para("b")))),
            item(
                para("two"),
                list(ordered: false, item(para("u")))))
    ])

    /// An item whose first text block sits in a nested list: both labels lead that block.
    static let stackedLabels = ChapterDocument(blocks: [
        list(ordered: true, start: 5, item(list(ordered: true, item(para("x")))))
    ])

    /// An item without text emits no label but still takes its number.
    static let itemWithoutText = ChapterDocument(blocks: [
        list(ordered: true, item(para("a")), item(), item(para("c")))
    ])

    static let repeatedNoteRefs = ChapterDocument(
        blocks: [
            para(
                t("Text"), noteRef("¹", .local("n1")), t(" and again"), noteRef("¹", .local("n1")), t(" then "),
                noteRef("[2]", .qualified(entry: "notes", anchor: "fn2")), t("."), noteRef("²", .local("n2")))
        ],
        notes: [
            "n1": [para("First note.")],
            "n2": [para("one"), para("two", anchor: "n2b")],
        ])

    static let imageOnly = ChapterDocument(blocks: [
        Block(anchor: "map", content: .image(Image(resource: "img1", alt: "A map")))
    ])

    static let objectsBetweenText = ChapterDocument(blocks: [
        para("A"),
        Block(anchor: "pic", content: .image(Image(resource: "img1", alt: "Not in the text"))),
        para("B", anchor: "b"),
        Block(anchor: "sb", content: .sceneBreak),
        para("C"),
    ])

    static let quotations = ChapterDocument(blocks: [
        heading(1, "Title"),
        quotation(para("q1"), para("q2"), anchor: "q"),
        quotation(),
        para("end"),
    ])

    static let linkAndBreak = ChapterDocument(blocks: [
        para(
            t("Go to "),
            .link(
                Link(
                    target: .external(url: "https://example.com/a/b"),
                    runs: [TextRun("site", marks: [.strong]), TextRun(" now")])),
            .hardBreak, t("x")),
        para("next"),
    ])

    static let inlineAnchors = ChapterDocument(blocks: [
        para(t("Go "), .anchor("mid"), t("on"), anchor: "p"),
        quotation(para(.anchor("q"), t("quoted")), anchor: "q"),
        para(.anchor("p"), .anchor("tail")),
    ])

    static let listStyles = ChapterDocument(blocks: [
        list(ordered: true, style: .lowerAlpha, item(para("x")), item(para("y"))),
        list(ordered: true, start: 4, style: .upperRoman, item(para("x")), item(para("y")), item(para("z"))),
    ])

    static let all: [NamedDocument] = [
        .init(name: "dawn", document: dawn),
        .init(name: "surrogatePairs", document: surrogatePairs),
        .init(name: "combining", document: combining),
        .init(name: "rtl", document: rtl),
        .init(name: "whitespace", document: whitespace),
        .init(name: "emptyBlocks", document: emptyBlocks),
        .init(name: "orderedFromThree", document: orderedFromThree),
        .init(name: "twoDigitNumbers", document: twoDigitNumbers),
        .init(name: "unorderedList", document: unorderedList),
        .init(name: "nestedLists", document: nestedLists),
        .init(name: "stackedLabels", document: stackedLabels),
        .init(name: "itemWithoutText", document: itemWithoutText),
        .init(name: "repeatedNoteRefs", document: repeatedNoteRefs),
        .init(name: "imageOnly", document: imageOnly),
        .init(name: "objectsBetweenText", document: objectsBetweenText),
        .init(name: "quotations", document: quotations),
        .init(name: "linkAndBreak", document: linkAndBreak),
        .init(name: "inlineAnchors", document: inlineAnchors),
        .init(name: "listStyles", document: listStyles),
    ]
}
