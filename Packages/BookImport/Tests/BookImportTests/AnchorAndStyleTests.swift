import Testing

@testable import BookImport

@Suite struct AnchorAndStyleTests {
    @Test func inlineAnchorsHaveAnEmptyRangeAndAnOffset() throws {
        let p = try Fixtures.inlineAnchors.projection()
        #expect(p.text == "Go on\nquoted\n")
        let anchors = p.inlines.filter { $0.kind == .anchor }
        #expect(anchors.map(\.path) == [[0, 1], [1, 0, 0], [2, 0], [2, 1]])
        #expect(anchors.map(\.range) == [3, 6, 13, 13].map { UTF16Range(location: $0, length: 0) })
        // "p" and "q" first appear on blocks, which come first in reading order; the later inline anchors lose.
        #expect(p.anchors == ["p": 0, "mid": 3, "q": 6, "tail": 13])
        #expect(Fixtures.inlineAnchors.issues() == [.duplicateAnchor("q"), .duplicateAnchor("p")])
    }

    @Test func listLabelsHaveRangesUnderTheirItemsPath() throws {
        let p = try Fixtures.stackedLabels.projection()
        let labels = p.inlines.filter { $0.kind == .listLabel }
        #expect(labels.map(\.path) == [[0, 0], [0, 0, 0, 0]])
        #expect(labels.map(\.range) == [UTF16Range(location: 0, length: 3), UTF16Range(location: 3, length: 3)])
    }

    @Test func alphaAndRomanStylesFormatTheLabels() throws {
        let p = try Fixtures.listStyles.projection()
        #expect(p.text == "a. x\nb. y\nIV. x\nV. y\nVI. z")
        #expect(ListNumbering.format(26, .lowerAlpha) == "z")
        #expect(ListNumbering.format(27, .lowerAlpha) == "aa")
        #expect(ListNumbering.format(52, .upperAlpha) == "AZ")
        #expect(ListNumbering.format(1994, .lowerRoman) == "mcmxciv")
        #expect(ListNumbering.format(3999, .upperRoman) == "MMMCMXCIX")
    }

    @Test func numbersAStyleCannotShowFallBackToDecimal() {
        #expect(ListNumbering.format(0, .lowerAlpha) == "0")
        #expect(ListNumbering.format(-2, .upperRoman) == "-2")
        #expect(ListNumbering.format(4000, .lowerRoman) == "4000")
    }

    @Test func styleIsStoredOnlyWhenNotDecimal() throws {
        let styled = String(decoding: try DocumentCodec.encode(Fixtures.listStyles), as: UTF8.self)
        #expect(styled.contains("\"style\":\"lowerAlpha\"") && styled.contains("\"style\":\"upperRoman\""))
        let plain = String(decoding: try DocumentCodec.encode(Fixtures.orderedFromThree), as: UTF8.self)
        #expect(!plain.contains("\"style\""))
    }

    @Test func nonASCIIIdentifiersAreReported() {
        let document = ChapterDocument(
            blocks: [para("a", anchor: "caf\u{E9}"), para(.anchor("ok"), t("b"))],
            notes: ["n\u{301}": [para("n")]])
        #expect(document.issues() == [.nonASCIIIdentifier("caf\u{E9}"), .nonASCIIIdentifier("n\u{301}")])
    }
}
