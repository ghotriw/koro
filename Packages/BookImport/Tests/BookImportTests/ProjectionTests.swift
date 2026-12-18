import Foundation
import Testing

@testable import BookImport

/// One line per range: `path kind [start,end)` plus marks, so a whole traversal reads as a table.
private func summary(_ projection: TextProjection) -> (blocks: [String], inlines: [String]) {
    func path(_ p: NodePath) -> String { p.map(String.init).joined(separator: ".") }
    func span(_ r: UTF16Range) -> String { "[\(r.location),\(r.upperBound))" }
    let blocks = projection.blocks.map { "\(path($0.path)) \($0.kind.rawValue) \(span($0.range))" }
    let inlines = projection.inlines.map {
        (["\(path($0.path)) \($0.kind.rawValue) \(span($0.range))"] + $0.marks.sorted().map(\.rawValue))
            .joined(separator: " ")
    }
    return (blocks, inlines)
}

private func project(_ document: ChapterDocument, _ scope: TextScope = .main) throws -> TextProjection {
    try document.projection(of: scope)
}

/// The text between two UTF-16 offsets, or nil when a boundary splits a scalar.
private func slice(_ text: String, _ range: UTF16Range) -> String? {
    let units = text.utf16
    guard range.location >= 0, range.upperBound <= units.count else { return nil }
    let start = units.index(units.startIndex, offsetBy: range.location)
    let end = units.index(start, offsetBy: range.length)
    return String(units[start..<end])
}

@Suite struct ProjectionTests {
    @Test func specificationExample() throws {
        let main = try project(Fixtures.dawn)
        #expect(main.text == "Dawn\n🌅 Bonjour!¹")
        #expect(
            summary(main).blocks == [
                "0 heading [0,4)",
                "1 paragraph [5,17)",
            ])
        #expect(
            summary(main).inlines == [
                "0.0 text [0,4)",
                "1.0 text [5,8)",
                "1.1 text [8,15) emphasis",
                "1.2 text [15,16)",
                "1.3 noteRef [16,17)",
            ])
        #expect(main.anchors == ["opening": 0])
        #expect(slice(main.text, UTF16Range(location: 8, length: 7)) == "Bonjour")
        #expect(slice(main.text, UTF16Range(location: 16, length: 1)) == "¹")

        let note = try project(Fixtures.dawn, .note("n1"))
        #expect(note.text == "A greeting.")
        #expect(summary(note).blocks == ["0 paragraph [0,11)"])
        #expect(Fixtures.dawn.scopes == [.main, .note("n1")])
    }

    @Test func surrogatePairsCountTwoUnitsAndFlagsAndFamiliesMore() throws {
        let p = try project(Fixtures.surrogatePairs)
        #expect(p.text == "a😀𝒳🇺🇦👨‍👩‍👧\nx😀y")
        #expect(summary(p).blocks == ["0 paragraph [0,17)", "1 paragraph [18,22)"])
        #expect(
            summary(p).inlines == [
                "0.0 text [0,3)", "0.1 text [3,5)", "0.2 text [5,9)", "0.3 text [9,17)", "1.0 text [18,22)",
            ])
        #expect(slice(p.text, UTF16Range(location: 9, length: 8)) == "👨‍👩‍👧")
        // A boundary inside a pair is detectable, so consumers can validate before use.
        #expect(slice(p.text, UTF16Range(location: 2, length: 1)) == nil)
    }

    @Test func combiningMarksAreNeverComposed() throws {
        let p = try project(Fixtures.combining)
        #expect(Array(p.text.utf16) == Array("e\u{301} n\u{303}\n".utf16) + [0x00E9])
        #expect(summary(p).blocks == ["0 paragraph [0,5)", "1 paragraph [6,7)"])
        #expect(
            summary(p).inlines == [
                "0.0 text [0,1)", "0.1 text [1,2)", "0.2 text [2,3)", "0.3 text [3,5)", "1.0 text [6,7)",
            ])

        // Swift compares canonically equivalent strings as equal, so compare code units and the hash.
        let composed = try project(ChapterDocument(blocks: [para("\u{E9}")]))
        let decomposed = try project(ChapterDocument(blocks: [para("e\u{301}")]))
        #expect(Array(composed.text.utf16) != Array(decomposed.text.utf16))
        #expect(composed.textHash != decomposed.textHash)
        #expect(composed.blocks[0].range.length == 1)
        #expect(decomposed.blocks[0].range.length == 2)
    }

    @Test func rightToLeftTextKeepsLogicalOrder() throws {
        let p = try project(Fixtures.rtl)
        #expect(p.text == "שלום עולם\nمرحبا\nabc שלום def")
        #expect(summary(p).blocks == ["0 paragraph [0,9)", "1 paragraph [10,15)", "2 paragraph [16,28)"])
        #expect(
            summary(p).inlines == [
                "0.0 text [0,9)", "1.0 text [10,15)", "2.0 text [16,20)", "2.1 text [20,24) strong", "2.2 text [24,28)",
            ])
        #expect(p.anchors == ["he": 0])
    }

    @Test func whitespaceIsKeptWithoutNormalization() throws {
        let p = try project(Fixtures.whitespace)
        #expect(
            Array(p.text.utf16) == Array("  lead \tx  \n\u{00A0}nb\u{00AD}sp\u{200B}\na\r\nb".utf16))
        #expect(summary(p).blocks == ["0 paragraph [0,11)", "1 paragraph [12,19)", "2 paragraph [20,24)"])
        #expect(
            summary(p).inlines == [
                "0.0 text [0,6)", "0.1 text [6,8)", "0.2 text [8,9)", "0.3 text [9,11)", "1.0 text [12,19)",
                "2.0 text [20,24)",
            ])
    }

    @Test func markdownSyntaxStaysLiteral() throws {
        let p = try project(ChapterDocument(blocks: [para("**not bold** `code` # no heading\n- no bullet")]))
        #expect(p.text == "**not bold** `code` # no heading\n- no bullet")
    }

    @Test func emptyBlocksStillTakeASeparator() throws {
        let p = try project(Fixtures.emptyBlocks)
        #expect(p.text == "A\n\n\nB\n")
        #expect(
            summary(p).blocks == [
                "0 paragraph [0,1)", "1 paragraph [2,2)", "2 paragraph [3,3)", "3 paragraph [4,5)", "4 heading [6,6)",
            ])
        #expect(summary(p).inlines == ["0.0 text [0,1)", "2.0 text [3,3)", "3.0 text [4,5)"])
        #expect(try project(ChapterDocument(blocks: [])).text == "")
        #expect(try project(ChapterDocument(blocks: [Block(content: .paragraph(inlines: []))])).text == "")
    }

    @Test func orderedListNumbersAreTextAndStartAtTheStoredNumber() throws {
        let p = try project(Fixtures.orderedFromThree)
        #expect(p.text == "Intro\n3. x\n4. y\n5. z")
        #expect(
            summary(p).blocks == [
                "0 paragraph [0,5)",
                "1 list [6,20)",
                "1.0 listItem [6,10)", "1.0.0 paragraph [6,10)",
                "1.1 listItem [11,15)", "1.1.0 paragraph [11,15)",
                "1.2 listItem [16,20)", "1.2.0 paragraph [16,20)",
            ])
        // The label lies inside its block and has an inline range of its own, under the item's path.
        #expect(
            summary(p).inlines == [
                "0.0 text [0,5)", "1.0 listLabel [6,9)", "1.0.0.0 text [9,10)", "1.1 listLabel [11,14)",
                "1.1.0.0 text [14,15)", "1.2 listLabel [16,19)", "1.2.0.0 text [19,20)",
            ])
        #expect(p.anchors == ["second": 11])
    }

    @Test func labelsGrowWithTheirDigits() throws {
        let p = try project(Fixtures.twoDigitNumbers)
        #expect(p.text == "9. a\n10. b\n11. c")
        #expect(
            summary(p).blocks == [
                "0 list [0,16)", "0.0 listItem [0,4)", "0.0.0 paragraph [0,4)", "0.1 listItem [5,10)",
                "0.1.0 paragraph [5,10)", "0.2 listItem [11,16)", "0.2.0 paragraph [11,16)",
            ])
    }

    @Test func unorderedBulletsEmitNothing() throws {
        #expect(try project(Fixtures.unorderedList).text == "a\nb")
    }

    @Test func nestedListsNumberEachListSeparately() throws {
        let p = try project(Fixtures.nestedLists)
        #expect(p.text == "1. one\n1. a\n2. b\n2. two\nu")
        #expect(
            summary(p).blocks == [
                "0 list [0,25)",
                "0.0 listItem [0,16)", "0.0.0 paragraph [0,6)",
                "0.0.1 list [7,16)",
                "0.0.1.0 listItem [7,11)", "0.0.1.0.0 paragraph [7,11)",
                "0.0.1.1 listItem [12,16)", "0.0.1.1.0 paragraph [12,16)",
                "0.1 listItem [17,25)", "0.1.0 paragraph [17,23)",
                "0.1.1 list [24,25)", "0.1.1.0 listItem [24,25)", "0.1.1.0.0 paragraph [24,25)",
            ])
        #expect(
            summary(p).inlines == [
                "0.0 listLabel [0,3)", "0.0.0.0 text [3,6)", "0.0.1.0 listLabel [7,10)", "0.0.1.0.0.0 text [10,11)",
                "0.0.1.1 listLabel [12,15)", "0.0.1.1.0.0 text [15,16)", "0.1 listLabel [17,20)",
                "0.1.0.0 text [20,23)",
                "0.1.1.0.0.0 text [24,25)",
            ])
    }

    @Test func labelsOfNestedItemsLeadTheirSharedFirstBlock() throws {
        let p = try project(Fixtures.stackedLabels)
        #expect(p.text == "5. 1. x")
        #expect(
            summary(p).blocks == [
                "0 list [0,7)", "0.0 listItem [0,7)", "0.0.0 list [0,7)", "0.0.0.0 listItem [0,7)",
                "0.0.0.0.0 paragraph [0,7)",
            ])
    }

    @Test func anItemWithoutTextEmitsNoLabelButKeepsItsNumber() throws {
        let p = try project(Fixtures.itemWithoutText)
        #expect(p.text == "1. a\n3. c")
        #expect(
            summary(p).blocks == [
                "0 list [0,9)", "0.0 listItem [0,4)", "0.0.0 paragraph [0,4)", "0.1 listItem [4,4)",
                "0.2 listItem [5,9)", "0.2.0 paragraph [5,9)",
            ])
    }

    @Test func repeatedReferencesShareOneNoteAndEmitTheirLabelsOnce() throws {
        let main = try project(Fixtures.repeatedNoteRefs)
        #expect(main.text == "Text¹ and again¹ then [2].²")
        #expect(
            summary(main).inlines == [
                "0.0 text [0,4)", "0.1 noteRef [4,5)", "0.2 text [5,15)", "0.3 noteRef [15,16)", "0.4 text [16,22)",
                "0.5 noteRef [22,25)", "0.6 text [25,26)", "0.7 noteRef [26,27)",
            ])
        let first = try project(Fixtures.repeatedNoteRefs, .note("n1"))
        #expect(first.text == "First note.")
        let second = try project(Fixtures.repeatedNoteRefs, .note("n2"))
        #expect(second.text == "one\ntwo")
        // An anchor belongs to the scope that holds it.
        #expect(second.anchors == ["n2b": 4])
        #expect(main.anchors.isEmpty)
        #expect(Fixtures.repeatedNoteRefs.scopes == [.main, .note("n1"), .note("n2")])
    }

    @Test func missingNoteScopeIsAnError() {
        #expect(throws: TextProjection.ProjectionError.missingNote("zz")) {
            try project(Fixtures.dawn, .note("zz"))
        }
    }

    @Test func imageOnlyChapterHasNoTextAndStaysNavigable() throws {
        let p = try project(Fixtures.imageOnly)
        #expect(p.text == "")
        #expect(summary(p).blocks == ["0 image [0,0)"])
        #expect(p.inlines.isEmpty)
        #expect(p.anchors == ["map": 0])
        #expect(p.textHash == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    @Test func objectsAnchorAtTheCurrentOffsetAndAddNoSeparator() throws {
        let p = try project(Fixtures.objectsBetweenText)
        #expect(p.text == "A\nB\nC")
        #expect(
            summary(p).blocks == [
                "0 paragraph [0,1)", "1 image [1,1)", "2 paragraph [2,3)", "3 sceneBreak [3,3)", "4 paragraph [4,5)",
            ])
        #expect(p.anchors == ["pic": 1, "b": 2, "sb": 3])
    }

    @Test func containersSpanTheirTextDescendants() throws {
        let p = try project(Fixtures.quotations)
        #expect(p.text == "Title\nq1\nq2\nend")
        #expect(
            summary(p).blocks == [
                "0 heading [0,5)", "1 quotation [6,11)", "1.0 paragraph [6,8)", "1.1 paragraph [9,11)",
                "2 quotation [11,11)", "3 paragraph [12,15)",
            ])
        #expect(p.anchors == ["q": 6])
    }

    @Test func linksSpanTheirRunsAndHardBreaksEmitOneLineFeed() throws {
        let p = try project(Fixtures.linkAndBreak)
        #expect(p.text == "Go to site now\nx\nnext")
        #expect(summary(p).blocks == ["0 paragraph [0,16)", "1 paragraph [17,21)"])
        #expect(
            summary(p).inlines == [
                "0.0 text [0,6)", "0.1 link [6,14)", "0.1.0 text [6,10) strong", "0.1.1 text [10,14)",
                "0.2 hardBreak [14,15)", "0.3 text [15,16)", "1.0 text [17,21)",
            ])
    }

    @Test func aRepeatedAnchorBelongsToTheFirstNodeInReadingOrder() throws {
        let document = ChapterDocument(blocks: [para("a", anchor: "x"), para("b", anchor: "x")])
        #expect(try project(document).anchors == ["x": 0])
        #expect(document.issues() == [.duplicateAnchor("x")])
    }

    @Test(arguments: Fixtures.all)
    func everyRangeIsInsideTheTextAndInsideItsParent(fixture: NamedDocument) throws {
        for scope in fixture.document.scopes {
            let p = try project(fixture.document, scope)
            let length = p.text.utf16.count
            for r in p.blocks.map(\.range) + p.inlines.map(\.range) {
                #expect(r.location >= 0 && r.upperBound <= length, "\(fixture.name) \(scope)")
            }
            #expect(p.anchors.values.allSatisfy { (0...length).contains($0) })
            // A node lies inside the nearest earlier node whose path is a prefix of its own.
            for (index, block) in p.blocks.enumerated() where block.path.count > 1 {
                let parent = p.blocks[..<index].last {
                    block.path.starts(with: $0.path) && $0.path.count < block.path.count
                }
                if let parent {
                    #expect(
                        parent.range.location <= block.range.location
                            && block.range.upperBound <= parent.range.upperBound,
                        "\(fixture.name) \(block.path)")
                }
            }
            #expect(p.textHash.count == 64)
        }
    }

    @Test func equalTextHasEqualHashAndDifferentTextDoesNot() throws {
        let a = try project(ChapterDocument(blocks: [para("same")]))
        let b = try project(ChapterDocument(blocks: [para(t("sa", .strong), t("me", .emphasis))]))
        let c = try project(ChapterDocument(blocks: [para("Same")]))
        #expect(a.textHash == b.textHash)
        #expect(a.textHash != c.textHash)
    }
}
