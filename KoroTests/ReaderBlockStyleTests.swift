import BookImport
import Foundation
import Testing

@testable import Koro
@testable import KoroLibrary

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

private func run(_ text: String, _ marks: Set<Mark> = []) -> Inline { .text(TextRun(text, marks: marks)) }
private func para(_ text: String, _ marks: Set<Mark> = []) -> Block {
    Block(content: .paragraph(inlines: [run(text, marks)]))
}
private func heading(_ level: Int, _ text: String) -> Block {
    Block(content: .heading(level: level, inlines: [run(text)]))
}
private func item(_ blocks: Block...) -> ListItem { ListItem(blocks: blocks) }

/// One chapter with every kind of block, in the Unicode cases that shift offsets.
private func sampleDocument(_ text: String = "x") -> ChapterDocument {
    ChapterDocument(blocks: [
        heading(1, "Title \(text)"),
        para("Body \(text)"),
        Block(content: .quotation(blocks: [para("Quoted \(text)"), para("Second \(text)")])),
        Block(
            content: .list(
                List(ordered: false, items: [item(para("Bullet \(text)")), item(para("Another \(text)"))]))),
        Block(
            content: .list(
                List(
                    ordered: true, start: 4, style: .lowerRoman,
                    items: [item(para("Four \(text)")), item(para("Five \(text)"), para("More \(text)"))]))),
        Block(
            content: .paragraph(inlines: [
                run("Verse \(text)"), .hardBreak, run("line two", [.emphasis]), .hardBreak, run("line three"),
            ])),
        Block(content: .sceneBreak),
        heading(3, "Last"),
    ])
}

private nonisolated let unicodeCases = ["x", "𝄞😀", "e\u{301}a\u{308}", "مرحبا שלום", "👨‍👩‍👧🇺🇦"]

private func attributed(_ document: ChapterDocument, size: Double = 18, design: ReaderFontDesign = .standard)
    throws -> (NSAttributedString, TextProjection, [ReaderBlockStyle])
{
    let projection = try document.projection()
    let styles = ReaderBlockStyle.make(document: document, projection: projection)
    let result = MarkdownTextHelper.attributedString(
        from: projection, fontSize: size, fontDesign: design, lineSpacing: 1.4, textOpacity: 1, blocks: styles)
    return (result, projection, styles)
}

private func font(_ text: NSAttributedString, at index: Int) -> ReaderFont? {
    text.attribute(.font, at: index, effectiveRange: nil) as? ReaderFont
}

private func paragraphStyle(_ text: NSAttributedString, at index: Int) -> NSParagraphStyle? {
    text.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle
}

private func location(of needle: String, in text: String) -> Int {
    (text as NSString).range(of: needle).location
}

@Suite struct ReaderBlockStyleTests {
    @Test(arguments: unicodeCases)
    func theStyledStringEqualsTheProjectionForEveryKindOfBlock(text: String) throws {
        let (result, projection, styles) = try attributed(sampleDocument(text))
        #expect(!styles.isEmpty)
        #expect(result.string.utf16.elementsEqual(projection.text.utf16))
    }

    @Test(arguments: [ReaderFontDesign.standard, .rounded, .serif, .georgia])
    func everyFontDesignKeepsTheString(design: ReaderFontDesign) throws {
        let (result, projection, _) = try attributed(sampleDocument("𝄞"), design: design)
        #expect(result.string.utf16.elementsEqual(projection.text.utf16))
    }

    @Test func aMarkdownEntryGetsNoBlockStyles() {
        let projection = MarkdownProjection.make(body: "# not a heading\n- not a list")
        let plain = MarkdownTextHelper.attributedString(
            from: projection, fontSize: 18, fontDesign: .standard, lineSpacing: 1.5, textOpacity: 1)
        let styled = MarkdownTextHelper.attributedString(
            from: projection, fontSize: 18, fontDesign: .standard, lineSpacing: 1.5, textOpacity: 1, blocks: [])
        #expect(plain.isEqual(to: styled) || plain.string == styled.string)
        #expect(paragraphStyle(styled, at: 0)?.headIndent == 0)
        #expect(paragraphStyle(styled, at: 0)?.paragraphSpacing == 0)
        #expect(font(styled, at: 0)?.pointSize == 18)
    }

    @Test func styleRangesMatchTheProjectionsBlocks() throws {
        let (_, projection, styles) = try attributed(sampleDocument())
        let leaves = projection.blocks.filter { $0.kind == .heading || $0.kind == .paragraph }
        #expect(styles.map(\.range) == leaves.filter { $0.range.length > 0 }.map(\.range.nsRange))
    }

    @Test func headingsGetLargerBoldFontsByLevel() throws {
        let document = ChapterDocument(blocks: (1...6).map { heading($0, "H\($0)") } + [para("Body")])
        let (result, projection, _) = try attributed(document, size: 20)
        let sizes = (1...6).map { font(result, at: location(of: "H\($0)", in: projection.text))?.pointSize ?? 0 }
        #expect(sizes == sizes.sorted(by: >))
        #expect(sizes[0] > 20 && sizes[1] > sizes[2])
        let bold = font(result, at: location(of: "H1", in: projection.text))
        #expect(bold?.fontDescriptor.symbolicTraits.contains(heavy) == true)
        #expect(font(result, at: location(of: "Body", in: projection.text))?.pointSize == 20)
        let style = paragraphStyle(result, at: location(of: "H1", in: projection.text))
        #expect((style?.paragraphSpacingBefore ?? 0) > 0)
    }

    @Test func emphasisInsideAHeadingKeepsTheHeadingSize() throws {
        let document = ChapterDocument(blocks: [
            Block(content: .heading(level: 1, inlines: [run("Big "), run("slanted", [.emphasis])]))
        ])
        let (result, projection, _) = try attributed(document, size: 20)
        let at = location(of: "slanted", in: projection.text)
        #expect(font(result, at: at)?.pointSize == font(result, at: 0)?.pointSize)
        #expect(font(result, at: at)?.fontDescriptor.symbolicTraits.contains(slanted) == true)
    }

    @Test func aQuotationIsIndentedAndItalic() throws {
        let (result, projection, _) = try attributed(sampleDocument())
        let quoted = location(of: "Quoted", in: projection.text)
        let body = location(of: "Body", in: projection.text)
        #expect((paragraphStyle(result, at: quoted)?.headIndent ?? 0) > 0)
        #expect(
            paragraphStyle(result, at: quoted)?.firstLineHeadIndent == paragraphStyle(result, at: quoted)?.headIndent)
        #expect(paragraphStyle(result, at: body)?.headIndent == 0)
        #expect(font(result, at: quoted)?.fontDescriptor.symbolicTraits.contains(slanted) == true)
        #expect(font(result, at: body)?.fontDescriptor.symbolicTraits.contains(slanted) == false)
        // Only the quotation's edges keep space from the text around it.
        #expect((paragraphStyle(result, at: quoted)?.paragraphSpacingBefore ?? 0) > 0)
        let second = location(of: "Second", in: projection.text)
        #expect(paragraphStyle(result, at: second)?.paragraphSpacingBefore == 0)
    }

    @Test func aBulletedListIsIndented() throws {
        let (result, projection, _) = try attributed(sampleDocument())
        let bullet = location(of: "Bullet", in: projection.text)
        #expect((paragraphStyle(result, at: bullet)?.headIndent ?? 0) > 0)
        #expect(
            paragraphStyle(result, at: bullet)?.firstLineHeadIndent == paragraphStyle(result, at: bullet)?.headIndent)
    }

    @Test func aNumberedListHangsItsLabelAndKeepsTheProjectionsNumbers() throws {
        let (result, projection, styles) = try attributed(sampleDocument())
        // start 4 in lower-roman: the projection already holds "iv. " and "v. ".
        #expect(projection.text.contains("iv. Four"))
        #expect(projection.text.contains("v. Five"))
        let four = location(of: "iv. Four", in: projection.text)
        let style = try #require(paragraphStyle(result, at: four))
        #expect(style.firstLineHeadIndent == 0)
        #expect(style.headIndent > 0)
        // A second block of the same item lines up with its text, not with its label.
        let more = location(of: "More", in: projection.text)
        let continued = try #require(paragraphStyle(result, at: more))
        #expect(continued.firstLineHeadIndent == continued.headIndent)
        let five = try #require(paragraphStyle(result, at: location(of: "v. Five", in: projection.text)))
        #expect(continued.headIndent == five.headIndent)
        #expect(styles.contains { $0.indents == [.number(label: "iv. ", startsHere: true)] })
    }

    @Test(arguments: [(ListStyle.upperAlpha, "C. "), (.lowerAlpha, "c. "), (.upperRoman, "III. "), (.decimal, "3. ")])
    func labelsOfEveryStyleAreTheProjectionsOwn(style: ListStyle, label: String) throws {
        let document = ChapterDocument(blocks: [
            Block(content: .list(List(ordered: true, start: 3, style: style, items: [item(para("x"))])))
        ])
        let (result, projection, styles) = try attributed(document)
        #expect(projection.text == label + "x")
        #expect(result.string == projection.text)
        #expect(styles.first?.indents == [.number(label: label, startsHere: true)])
        #expect((paragraphStyle(result, at: 0)?.headIndent ?? 0) > 0)
    }

    @Test func nestedLabelsAddUpAndTheTextKeepsTheNestedIndent() throws {
        let inner = Block(content: .list(List(ordered: true, items: [item(para("deep"))])))
        let document = ChapterDocument(blocks: [
            Block(content: .list(List(ordered: true, start: 5, items: [item(inner), item(para("next"))])))
        ])
        let (result, projection, _) = try attributed(document)
        #expect(projection.text == "5. 1. deep\n6. next")
        let deep = try #require(paragraphStyle(result, at: 0))
        let next = try #require(paragraphStyle(result, at: location(of: "6.", in: projection.text)))
        #expect(deep.firstLineHeadIndent == 0)
        #expect(deep.headIndent > next.headIndent)
    }

    @Test func aQuotationInsideAnItemAndAListInsideAQuotationNest() throws {
        let document = ChapterDocument(blocks: [
            Block(
                content: .quotation(blocks: [
                    Block(content: .list(List(ordered: false, items: [item(para("in"))])))
                ])),
            para("out"),
        ])
        let (result, projection, styles) = try attributed(document)
        #expect(styles.first?.indents == [.quote, .bullet])
        let inside = try #require(paragraphStyle(result, at: location(of: "in", in: projection.text)))
        #expect(inside.headIndent > 0)
        #expect(paragraphStyle(result, at: location(of: "out", in: projection.text))?.headIndent == 0)
    }

    @Test func paragraphsAreSetApartAndListItemsSitCloser() throws {
        let document = ChapterDocument(blocks: [
            para("One"), para("Two"),
            Block(content: .list(List(ordered: false, items: [item(para("Item")), item(para("Next"))]))),
            Block(content: .quotation(blocks: [para("Quoted"), para("Again")])),
        ])
        let (result, projection, _) = try attributed(document, size: 20)
        func after(_ needle: String) -> CGFloat {
            paragraphStyle(result, at: location(of: needle, in: projection.text))?.paragraphSpacing ?? 0
        }
        #expect(after("One") > 0)
        #expect(after("Quoted") == after("One"))
        #expect(after("Item") > 0 && after("Item") < after("One"))
    }

    @Test func hardBreaksKeepTheLinesTogether() throws {
        let (result, projection, _) = try attributed(sampleDocument())
        let first = try #require(paragraphStyle(result, at: location(of: "Verse", in: projection.text)))
        let second = try #require(paragraphStyle(result, at: location(of: "line two", in: projection.text)))
        let third = try #require(paragraphStyle(result, at: location(of: "line three", in: projection.text)))
        // No space between the lines of one block; the space after the block goes to its last line.
        #expect(first.paragraphSpacing == 0)
        #expect(second.paragraphSpacing == 0)
        #expect(third.paragraphSpacing > 0)
        let slanted = font(result, at: location(of: "line two", in: projection.text))
        #expect(slanted?.fontDescriptor.symbolicTraits.contains(self.slanted) == true)
    }

    @Test func rightToLeftAndCombiningTextStyleAtTheirOwnRanges() throws {
        let document = ChapterDocument(blocks: [
            heading(2, "مرحبا"), para("e\u{301}a\u{308}"), Block(content: .quotation(blocks: [para("שלום 😀")])),
        ])
        let (result, projection, styles) = try attributed(document, size: 20)
        #expect(result.string.utf16.elementsEqual(projection.text.utf16))
        #expect(
            styles.map(\.range) == [
                NSRange(location: 0, length: 5), NSRange(location: 6, length: 4), NSRange(location: 11, length: 7),
            ])
        #expect((font(result, at: 0)?.pointSize ?? 0) > 20)
        #expect(font(result, at: 6)?.pointSize == 20)
        #expect(paragraphStyle(result, at: 6)?.headIndent == 0)
        #expect((paragraphStyle(result, at: 11)?.headIndent ?? 0) > 0)
        // The surrogate pair of the emoji is inside the quote's range.
        #expect(paragraphStyle(result, at: 16)?.headIndent == paragraphStyle(result, at: 11)?.headIndent)
    }

    @Test func linksAndNoteReferencesKeepTheirRangesOverTheNewAttributes() throws {
        let document = ChapterDocument(
            blocks: [
                Block(
                    content: .quotation(blocks: [
                        Block(
                            content: .paragraph(inlines: [
                                run("see "),
                                .link(Link(target: .anchor("a"), runs: [TextRun("here", marks: [.strong])])),
                                .noteRef(NoteRef(label: "†", target: .local("n1"))),
                            ]))
                    ])),
                Block(anchor: "a", content: .paragraph(inlines: [run("target")])),
            ], notes: ["n1": [para("note")]])
        let (result, projection, _) = try attributed(document)
        let label = projection.inlines.first { $0.kind == .noteRef }
        #expect(label.map { (projection.text as NSString).substring(with: $0.range.nsRange) } == "†")
        let strong = location(of: "here", in: projection.text)
        #expect(font(result, at: strong)?.fontDescriptor.symbolicTraits.contains(heavy) == true)
        #expect(font(result, at: strong)?.fontDescriptor.symbolicTraits.contains(slanted) == true)
        #expect(result.string.utf16.elementsEqual(projection.text.utf16))
    }

    @Test func rangesOutsideTheTextAreIgnoredNotCrashing() {
        let projection = (try? TextProjection(text: "abc")) ?? .emptyProjection
        let bad = [
            ReaderBlockStyle(range: NSRange(location: 2, length: 9), role: .paragraph, indents: []),
            ReaderBlockStyle(range: NSRange(location: -1, length: 2), role: .paragraph, indents: [.quote]),
        ]
        let result = MarkdownTextHelper.attributedString(
            from: projection, fontSize: 18, fontDesign: .standard, lineSpacing: 1.4, textOpacity: 1, blocks: bad)
        #expect(result.string == "abc")
    }

    #if os(macOS)
        @Test @MainActor
        func theTranscriptStorageEqualsTheProjectionAndHighlightsOverTheStyles() throws {
            for text in unicodeCases {
                let document = sampleDocument(text)
                let projection = try document.projection()
                let styles = ReaderBlockStyle.make(document: document, projection: projection)
                let view = TranscriptTextView(
                    projection: projection, activeRange: nil, fontSize: 18, lineSpacing: 1.5, fontDesign: .standard,
                    textOpacity: 1, highlightColor: .yellow, onWordTapped: { _ in }, blockStyles: styles)
                let storage = NSTextStorage()
                let coordinator = TranscriptTextView.Renderer(view)
                view.render(in: storage, coordinator: coordinator) { _, _ in }
                #expect(storage.string.utf16.elementsEqual(projection.text.utf16))

                // The spoken word and a note's underline sit on top of the block attributes.
                let word = (projection.text as NSString).range(of: "Quoted")
                var active = view
                active.activeRange = word
                active.noteRanges = [word]
                active.render(in: storage, coordinator: coordinator) { _, _ in }
                #expect(storage.attribute(.foregroundColor, at: word.location, effectiveRange: nil) != nil)
                #expect(storage.attribute(.underlineStyle, at: word.location, effectiveRange: nil) != nil)
                #expect(
                    (storage.attribute(.paragraphStyle, at: word.location, effectiveRange: nil) as? NSParagraphStyle)?
                        .headIndent ?? 0 > 0)
                #expect(storage.string.utf16.elementsEqual(projection.text.utf16))
            }
        }
    #endif

    #if os(macOS)
        private var heavy: NSFontDescriptor.SymbolicTraits { .bold }
        private var slanted: NSFontDescriptor.SymbolicTraits { .italic }
    #else
        private var heavy: UIFontDescriptor.SymbolicTraits { .traitBold }
        private var slanted: UIFontDescriptor.SymbolicTraits { .traitItalic }
    #endif
}
