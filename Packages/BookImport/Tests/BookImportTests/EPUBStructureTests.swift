import Foundation
import Testing

@testable import BookImport

/// Imports a built EPUB, checks the book's own consistency and the text against the spine.
@discardableResult
func importChecked(
    _ builder: EPUBBuilder, limits: ImportLimits = .default, checkText: Bool = true,
    sourceLocation: SourceLocation = #_sourceLocation
) throws -> ImportResult {
    let result = try EPUBImporter.importBook(at: try builder.build(), limits: limits)
    #expect(result.book.issues() == [], sourceLocation: sourceLocation)
    if checkText {
        try SourceText.expectNoLossOrDuplication(
            result.book, sources: builder.sources(), sourceLocation: sourceLocation)
    }
    return result
}

func text(_ chapter: Chapter) throws -> String { try chapter.document.projection().text }

@Suite struct EPUBStructureTests {
    @Test func readsMetadataSpineOrderAndContents() throws {
        var epub = EPUBBuilder()
        epub.extraMetadata = """
            <dc:contributor opf:role="edt">Eve Editor</dc:contributor><dc:publisher>Pub</dc:publisher>
            """
        epub.chapter("two.xhtml", "<h1 id=\"t\">Second</h1><p>Beta.</p>")
        epub.chapter("one.xhtml", "<h1>First</h1><p>Alpha.</p>")
        // The spine order is the order of the items, not of the contents.
        epub.items.swapAt(0, 1)
        epub.navXHTML = EPUBBuilder.nav([("The first", "one.xhtml", []), ("The second", "two.xhtml#t", [])])
        let result = try importChecked(epub)
        let book = result.book

        #expect(book.metadata.title == "Test Book")
        #expect(book.metadata.language == "en")
        #expect(
            book.metadata.credits == [
                Credit(name: "Ann Author", role: "author"), Credit(name: "Eve Editor", role: "editor"),
                Credit(name: "Pub", role: "publisher"),
            ])
        #expect(book.chapters.map(\.id) == ["c1", "c2"])
        #expect(try book.chapters.map(text) == ["First\nAlpha.", "Second\nBeta."])
        #expect(book.chapters.map(\.title) == ["The first", "The second"])
        let anchor = try #require(book.contents[1].target?.anchor)
        #expect(book.contents[1].target?.chapter == "c2")
        #expect(try book.chapters[1].document.projection().anchors[anchor] == 0)
        #expect(book.source.format == "epub" && book.source.importerVersion == EPUBImporter.importerVersion)
        #expect(book.source.fileHash.count == 64)
    }

    @Test func importsWithoutContents() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<h1>Alpha</h1><p>Text.</p>")
        epub.chapter("b.xhtml", "<p>No heading here.</p>")
        let book = try importChecked(epub).book
        #expect(book.contents.isEmpty)
        #expect(book.chapters.map(\.title) == ["Alpha", nil])
    }

    @Test func dropsContentsWhoseItemsAllLeadToTheStartOfOneFile() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>Alpha.</p>")
        epub.chapter("b.xhtml", "<p>Beta.</p>")
        epub.navXHTML = EPUBBuilder.nav([("One", "a.xhtml", []), ("Two", "a.xhtml", []), ("Three", "a.xhtml", [])])
        let result = try importChecked(epub)
        #expect(result.book.contents.isEmpty)
        #expect(result.book.chapters.map(\.title) == [nil, nil])
        #expect(result.report.warnings.contains { $0.kind == .contents && $0.detail.contains("damaged") })
    }

    @Test func keepsContentsWhereTwoItemsShareTheStartOfAFile() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>Alpha.</p>")
        epub.navXHTML = EPUBBuilder.nav([("Part One", "a.xhtml", []), ("Chapter One", "a.xhtml", [])])
        let book = try importChecked(epub).book
        #expect(book.contents.map(\.label) == ["Part One", "Chapter One"])
    }

    @Test func titlesAChapterByAShortBoldFirstParagraphOnly() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p><b>PROLOGUE</b></p><p>Text.</p>")
        epub.chapter("b.xhtml", "<p><b>Morning.</b></p><p>Text.</p>")
        epub.chapter("c.xhtml", "<p><b>Bold</b> and not only.</p>")
        epub.chapter("d.xhtml", "<p>\"No.\" she said.</p>")
        epub.chapter("e.xhtml", "<p><b>\(String(repeating: "Long ", count: 20))</b></p>")
        epub.chapter("f.xhtml", "<p><b>“No.”</b></p>")
        epub.chapter("g.xhtml", "<p><b>Why?</b></p>")
        epub.chapter("h.xhtml", "<p><b>(Stop!)</b></p>")
        epub.chapter("i.xhtml", "<p><b>« Non ! »</b></p>")
        epub.chapter("j.xhtml", "<p><b>« Non\u{00A0}!\u{00A0}»</b></p>")
        let book = try importChecked(epub).book
        #expect(book.chapters.map(\.title) == ["PROLOGUE", nil, nil, nil, nil, nil, nil, nil, nil, nil])
    }

    @Test func aHeadingWinsOverABoldFirstParagraph() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p><b>Bold</b></p><h2>Heading</h2><p>Text.</p>")
        #expect(try importChecked(epub).book.chapters.map(\.title) == ["Heading"])
    }

    @Test func readsTheNCXWhenThereIsNoNavigationDocument() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<h1>A</h1><p id=\"x\">Text.</p>")
        epub.ncx = """
            <?xml version="1.0"?>
            <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1"><navMap>
            <navPoint id="p1"><navLabel><text>Part</text></navLabel><content src="a.xhtml"/>
            <navPoint id="p2"><navLabel><text>Inside</text></navLabel><content src="a.xhtml#x"/></navPoint></navPoint>
            </navMap></ncx>
            """
        let book = try importChecked(epub).book
        #expect(book.contents.map(\.label) == ["Part"])
        #expect(book.contents[0].children.map(\.label) == ["Inside"])
        #expect(book.contents[0].children[0].target?.anchor != nil)
    }

    @Test func keepsAuxiliaryDocumentsInPlaceAndMarksThem() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>One.</p>")
        epub.chapter("notes.xhtml", "<p>Auxiliary.</p>", linear: false)
        epub.chapter("c.xhtml", "<p>Three.</p>")
        let book = try importChecked(epub).book
        #expect(try book.chapters.map(text) == ["One.", "Auxiliary.", "Three."])
        #expect(book.chapters.map(\.isPrimary) == [true, false, true])
    }

    @Test func contentsItemsUnderAGroupWithoutALinkSplitTheirFile() throws {
        var epub = EPUBBuilder()
        epub.chapter("cover.xhtml", "<p>Cover.</p>")
        epub.chapter(
            "part.xhtml",
            "<p>Before the first entry.</p><h2 id=\"m\">Morning</h2><p>Sun.</p><h2 id=\"e\">Evening</h2><p>Moon.</p>",
            linear: false)
        epub.navXHTML = EPUBBuilder.nav([
            ("Part", nil, [("Dawn", "part.xhtml#m", []), ("Dusk", "part.xhtml#e", [])] as [Any])
        ])
        let book = try importChecked(epub).book
        #expect(
            try book.chapters.map(text) == ["Cover.", "Before the first entry.", "Morning\nSun.", "Evening\nMoon."])
        #expect(book.chapters.map(\.title) == [nil, nil, "Dawn", "Dusk"])
        #expect(book.chapters.map(\.isPrimary) == [true, false, false, false])
        #expect(book.contents[0].target == nil)
        #expect(book.contents[0].children.map(\.target?.chapter) == [book.chapters[2].id, book.chapters[3].id])
        // The path alone leads to the start of the document only.
        #expect(
            book.sourceReferences.filter { $0.path.hasSuffix("part.xhtml") && $0.fragment == nil }.map(\.chapter)
                == [book.chapters[1].id])
    }

    @Test func sectionsNestedUnderALinkedItemDoNotSplitItsChapter() throws {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml",
            "<h1 id=\"one\">One</h1><h2 id=\"s1\">First</h2><h2 id=\"s2\">Second</h2><h1 id=\"two\">Two</h1><p>End.</p>"
        )
        epub.chapter("b.xhtml", "<h1>Three</h1><h2 id=\"s1\">Third</h2><h2 id=\"s2\">Fourth</h2>")
        epub.navXHTML = EPUBBuilder.nav([
            ("One", "a.xhtml#one", [("First", "a.xhtml#s1", []), ("Second", "a.xhtml#s2", [])] as [Any]),
            ("Two", "a.xhtml#two", []),
            ("Three", "b.xhtml", [("Third", "b.xhtml#s1", []), ("Fourth", "b.xhtml#s2", [])] as [Any]),
        ])
        let book = try importChecked(epub).book
        #expect(
            try book.chapters.map(text) == ["One\nFirst\nSecond", "Two\nEnd.", "Three\nThird\nFourth"])
        #expect(book.chapters.map(\.title) == ["One", "Two", "Three"])
        #expect(book.contents[0].children.map(\.target?.chapter) == ["c1", "c1"])
    }

    @Test func aFileWithOneContentsItemOrItemsAtOnePlaceStaysWhole() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>1</p><h1 id=\"t\">Title</h1>")
        epub.chapter("b.xhtml", "<div id=\"part\"><h1 id=\"ch\">Two</h1></div><p>Text.</p>")
        epub.navXHTML = EPUBBuilder.nav([
            ("One", "a.xhtml#t", []), ("Part", "b.xhtml#part", []), ("Two", "b.xhtml#ch", []),
        ])
        #expect(try importChecked(epub).book.chapters.map(\.id) == ["c1", "c2"])
    }

    @Test func nestedContentsKeepTheirShape() throws {
        var epub = EPUBBuilder()
        for name in ["a", "b", "c"] { epub.chapter("\(name).xhtml", "<h1>\(name)</h1>") }
        epub.navXHTML = EPUBBuilder.nav([
            (
                "Part I", nil,
                [("A", "a.xhtml", [("A deep", "a.xhtml", [] as [Any])] as [Any]), ("B", "b.xhtml", [])] as [Any]
            ),
            ("C", "c.xhtml", []),
        ])
        let book = try importChecked(epub).book
        #expect(book.contents.map(\.label) == ["Part I", "C"])
        #expect(book.contents[0].children.map(\.label) == ["A", "B"])
        #expect(book.contents[0].children[0].children.map(\.label) == ["A deep"])
        #expect(book.contents[0].children[0].children[0].target == ContentsTarget(chapter: "c1"))
    }

    @Test func missingAndRepeatedAnchorsAreRepairedAndReported() throws {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml",
            "<h1 id=\"same\">One</h1><p id=\"same\">Two</p><p><a href=\"#gone\">dead</a> <a href=\"#same\">live</a></p>"
        )
        epub.navXHTML = EPUBBuilder.nav([("Gone", "a.xhtml#nowhere", []), ("Same", "a.xhtml#same", [])])
        let result = try importChecked(epub)
        let book = result.book
        #expect(book.contents[0].target == ContentsTarget(chapter: "c1"))
        let same = try #require(book.contents[1].target?.anchor)
        // The first element with a repeated id owns it.
        #expect(try book.chapters[0].document.projection().anchors[same] == 0)
        #expect(result.report.warnings.contains { $0.kind == .duplicateAnchor && $0.detail == "same" })
        #expect(result.report.warnings.contains { $0.kind == .missingAnchor })
        #expect(book.chapters[0].document.issues().isEmpty)
    }

    @Test func aChapterWithOnlyAnImageHasNoTextAndKeepsItsResource() throws {
        var epub = EPUBBuilder()
        epub.image("pic.png", bytes: [1, 2, 3, 4, 5])
        epub.chapter("plate.xhtml", "<div><img src=\"pic.png\" alt=\"A plate\"/></div>")
        epub.chapter(
            "svg.xhtml",
            "<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\"><image xlink:href=\"pic.png\"/></svg>"
        )
        epub.chapter("after.xhtml", "<p>After.</p>")
        let result = try importChecked(epub)
        let book = result.book
        #expect(try book.chapters.map(text) == ["", "", "After."])
        #expect(book.resources.count == 1)
        let resource = try #require(book.resources.first)
        #expect(resource.mediaType == "image/png")
        #expect(resource.hash == BookDocument.hash(Data([1, 2, 3, 4, 5])))
        #expect(
            book.chapters[0].document.blocks == [Block(content: .image(Image(resource: resource.id, alt: "A plate")))])
        #expect(book.chapters[1].document.blocks == [Block(content: .image(Image(resource: resource.id)))])
    }

    @Test func aMissingImageKeepsItsAltTextAndIsReported() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>Text.</p><img src=\"lost.png\" alt=\"Lost\"/>")
        let result = try importChecked(epub)
        guard case .image(let image) = result.book.chapters[0].document.blocks[1].content else {
            Issue.record("expected an image block")
            return
        }
        #expect(image.alt == "Lost")
        #expect(result.book.resources.isEmpty)
        #expect(result.report.issues.contains { $0.kind == .missingResource })
    }

    @Test func aPageImageInTheSpineBecomesAnImageChapter() throws {
        var epub = EPUBBuilder()
        epub.items.append(
            EPUBBuilder.Item(
                id: "cover-page", href: "cover.jpg", mediaType: "image/jpeg", data: Data([9, 9, 9])))
        epub.chapter("a.xhtml", "<p>Text.</p>")
        let book = try importChecked(epub).book
        #expect(book.chapters.count == 2)
        #expect(book.resources.map(\.mediaType) == ["image/jpeg"])
    }

    @Test func findsTheCoverAndReadsCreditRoles() throws {
        var epub = EPUBBuilder()
        epub.image("cover.png", bytes: [7, 7])
        epub.coverImageID = "cover-png"
        epub.chapter("a.xhtml", "<p>Text.</p>")
        let book = try importChecked(epub).book
        let cover = try #require(book.cover)
        let resource = try #require(book.resources.first { $0.id == cover })
        #expect(resource.path == "OEBPS/cover.png")
        #expect(resource.hash == BookDocument.hash(Data([7, 7])))
    }

    @Test func aDocumentNamedTwiceInTheSpineIsKeptOnce() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>Once.</p>")
        epub.items.append(epub.items[0])
        let result = try importChecked(epub, checkText: false)
        #expect(result.book.chapters.count == 1)
        #expect(result.report.warnings.contains { $0.kind == .spine })
    }
}
