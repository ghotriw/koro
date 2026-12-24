import BookImport
import Foundation
import SwiftData
import Testing

@testable import Koro
@testable import KoroLibrary

private func para(_ text: String) -> Block { Block(content: .paragraph(inlines: [.text(TextRun(text))])) }
private func image(_ alt: String?) -> Block {
    Block(content: .image(BookImport.Image(resource: "pic.png", alt: alt)))
}

private func chapter(_ blocks: [Block]) throws -> BookChapter { try chapter(UUID(), blocks) }

private func chapter(_ id: UUID, _ blocks: [Block]) throws -> BookChapter {
    let document = ChapterDocument(blocks: blocks)
    let projection = try document.projection()
    return BookChapter(
        entryID: id,
        content: .init(
            identity: projection.identity, projection: projection,
            imagePlacements: document.imagePlacements(in: projection),
            blockStyles: ReaderBlockStyle.make(document: document, projection: projection)))
}

private func unreadable() -> BookChapter { unreadable(UUID()) }
private func unreadable(_ id: UUID) -> BookChapter { BookChapter(entryID: id, content: nil) }

private func text(_ chapter: BookChapter) -> String { chapter.content?.projection.text ?? BookText.placeholder }

private let unicodeEdges = ["𝄞😀 start", "e\u{301} middle a\u{308}", "end 👨‍👩‍👧", "x"]

// MARK: - Text

@Test func theBookTextIsTheChaptersJoinedBySeparators() throws {
    let chapters = try [chapter([para("One"), para("Two")]), unreadable(), chapter([]), chapter([para("Last 😀")])]
    let book = try BookText(chapters: chapters)
    #expect(book.projection.text == chapters.map(text).joined(separator: BookText.separator))
    #expect(book.projection.text == "One\nTwo\nThis chapter cannot be opened\n\nLast 😀")
    #expect(book.map.length == book.projection.text.utf16.count)
    #expect(book.projection.anchors.isEmpty)
    #expect(book.hasPlaceholder)
}

@Test func theBookProjectionHoldsShiftedBlocksAndInlinesThatPassTheInitializerChecks() throws {
    let chapters = try unicodeEdges.map { try chapter([para($0), para("more \($0)")]) }
    let book = try BookText(chapters: chapters)
    let text = book.projection.text as NSString
    for block in book.projection.blocks where block.kind == .paragraph {
        // Every block names exactly the text of its chapter's block.
        let segment = book.map.segments[block.path[0]]
        let source = try #require(chapters[block.path[0]].content).projection
        let local = try #require(source.blocks.first { Array($0.path) == Array(block.path.dropFirst()) })
        #expect(
            text.substring(with: block.range.nsRange) == (source.text as NSString).substring(with: local.range.nsRange))
        #expect(block.range.location - segment.start == local.range.location)
    }
    let inlineCount: Int = chapters.map { $0.content?.projection.inlines.count ?? 0 }.reduce(0, +)
    let blockCount: Int = chapters.map { $0.content?.projection.blocks.count ?? 0 }.reduce(0, +)
    #expect(book.projection.inlines.count == inlineCount)
    #expect(book.projection.blocks.count == blockCount)
}

@Test func aPlaceholderIsAParagraphOfItsOwn() throws {
    let a = UUID()
    let b = UUID()
    let book = try BookText(chapters: [chapter([para("One")]), unreadable(a), chapter(b, [para("Two")])])
    let range = try #require(book.map.placeholderRange(of: a))
    #expect((book.projection.text as NSString).substring(with: range) == BookText.placeholder)
    #expect(book.projection.blocks.contains { $0.kind == .paragraph && $0.range.nsRange == range })
    #expect(book.blockStyles.contains { $0.range == range && $0.role == .paragraph })
    #expect(book.map.chapterIDs.contains(a) == false)
    #expect(book.map.bookRange(of: a) == nil)
}

// MARK: - Map

@Test func offsetsRoundTripAtEveryBoundaryOfEveryChapter() throws {
    let ids = (0..<4).map { _ in UUID() }
    let chapters = try zip(ids, unicodeEdges).map { try chapter($0, [para($1)]) }
    let book = try BookText(chapters: chapters)
    let map = book.map
    var expectedStart = 0
    for (id, chapter) in zip(ids, chapters) {
        let length = text(chapter).utf16.count
        let range = try #require(map.bookRange(of: id))
        #expect(range == NSRange(location: expectedStart, length: length))
        for local in 0...length {
            let offset = try #require(map.bookOffset(chapter: id, offset: local))
            let back = try #require(map.position(atBoundary: offset))
            #expect(back.entryID == id && back.offset == local)
        }
        #expect(map.bookOffset(chapter: id, offset: length + 1) == nil)
        #expect(map.bookOffset(chapter: id, offset: -1) == nil)
        expectedStart += length + 1
    }
    #expect(map.bookOffset(chapter: UUID(), offset: 0) == nil)
}

@Test func theStartAndEndOfTheBookBelongToTheFirstAndLastChapter() throws {
    let first = UUID()
    let last = UUID()
    let book = try BookText(chapters: [chapter(first, [para("Aa")]), chapter(last, [para("Bb")])])
    #expect(book.map.position(atBoundary: 0)?.entryID == first)
    #expect(book.map.position(atBoundary: 0)?.offset == 0)
    #expect(book.map.position(atBoundary: book.map.length)?.entryID == last)
    #expect(book.map.position(atBoundary: book.map.length)?.offset == 2)
    #expect(book.map.position(atBoundary: -1) == nil)
    #expect(book.map.position(atBoundary: book.map.length + 1) == nil)
    #expect(book.map.chapterID(atCharacter: 0) == first)
    #expect(book.map.chapterID(atCharacter: book.map.length - 1) == last)
    #expect(book.map.chapterID(atCharacter: book.map.length) == nil)
}

@Test func aSeparatorBelongsToTheChapterAfterIt() throws {
    let a = UUID()
    let b = UUID()
    let book = try BookText(chapters: [chapter(a, [para("Aa")]), chapter(b, [para("Bb")])])
    // "Aa\nBb": the separator is character 2.
    #expect(book.projection.text == "Aa\nBb")
    #expect(book.map.chapterID(atCharacter: 1) == a)
    #expect(book.map.chapterID(atCharacter: 2) == b)
    #expect(book.map.chapterID(atCharacter: 3) == b)
    // As a boundary, 2 is the end of the first chapter and 3 the start of the second.
    #expect(book.map.position(atBoundary: 2)?.entryID == a)
    #expect(book.map.position(atBoundary: 3)?.entryID == b)
    #expect(book.map.position(atBoundary: 3)?.offset == 0)
    // The separator itself has no chapter range.
    #expect(book.map.chapterRange(of: NSRange(location: 2, length: 1)) == nil)
}

@Test func aRangeAcrossAChapterBoundaryHasNoChapterRange() throws {
    let a = UUID()
    let b = UUID()
    let book = try BookText(chapters: [chapter(a, [para("Aa 😀")]), chapter(b, [para("Bb")])])
    #expect(book.map.chapterRange(of: NSRange(location: 1, length: 5)) == nil)
    #expect(book.map.chapterRange(of: NSRange(location: 0, length: 6)) == nil)
    #expect(book.map.chapterRange(of: NSRange(location: 0, length: 99)) == nil)
    #expect(book.map.chapterRange(of: NSRange(location: -1, length: 2)) == nil)
    let inside = try #require(book.map.chapterRange(of: NSRange(location: 3, length: 2)))
    #expect(inside.entryID == a && inside.range == NSRange(location: 3, length: 2))
    let whole = try #require(book.map.chapterRange(of: NSRange(location: 6, length: 2)))
    #expect(whole.entryID == b && whole.range == NSRange(location: 0, length: 2))
    // A caret at either edge of a chapter stays in it.
    #expect(book.map.chapterRange(of: NSRange(location: 5, length: 0))?.entryID == a)
    #expect(book.map.chapterRange(of: NSRange(location: 6, length: 0))?.entryID == b)
}

@Test func aPlaceholderAndItsSeparatorsBelongToNoChapter() throws {
    let a = UUID()
    let p = UUID()
    let b = UUID()
    let book = try BookText(chapters: [chapter(a, [para("Aa")]), unreadable(p), chapter(b, [para("Bb")])])
    let hole = try #require(book.map.placeholderRange(of: p))
    #expect(hole.location == 3)
    for offset in hole.location...NSMaxRange(hole) { #expect(book.map.position(atBoundary: offset) == nil) }
    for offset in hole.location..<NSMaxRange(hole) { #expect(book.map.chapterID(atCharacter: offset) == nil) }
    #expect(book.map.chapterID(atCharacter: 2) == nil)  // The separator before the placeholder.
    #expect(book.map.chapterID(atCharacter: NSMaxRange(hole)) == b)  // The separator after it.
    #expect(book.map.chapterRange(of: hole) == nil)
    #expect(book.map.chapterRange(of: NSRange(location: hole.location + 1, length: 3)) == nil)
    #expect(book.map.chapterRange(of: NSRange(location: 0, length: NSMaxRange(hole))) == nil)
    #expect(book.map.position(atBoundary: 2)?.entryID == a)
    #expect(book.map.position(atBoundary: NSMaxRange(hole) + 1)?.entryID == b)
}

@Test func anEmptyChapterAndAnImageOnlyChapterKeepTheirPlace() throws {
    let a = UUID()
    let empty = UUID()
    let picture = UUID()
    let b = UUID()
    let book = try BookText(chapters: [
        chapter(a, [para("Aa")]), chapter(empty, []), chapter(picture, [image("Map")]), chapter(b, [para("Bb")]),
    ])
    #expect(book.projection.text == "Aa\n\n\nBb")
    #expect(book.map.bookRange(of: empty) == NSRange(location: 3, length: 0))
    #expect(book.map.bookRange(of: picture) == NSRange(location: 4, length: 0))
    #expect(book.map.position(atBoundary: 3)?.entryID == empty)
    #expect(book.map.position(atBoundary: 4)?.entryID == picture)
    #expect(book.map.position(atBoundary: 5)?.entryID == b)
    #expect(book.map.chapterRange(of: NSRange(location: 3, length: 0))?.entryID == empty)
    // The separators after them belong to the next chapter.
    #expect(book.map.chapterID(atCharacter: 2) == empty)
    #expect(book.map.chapterID(atCharacter: 3) == picture)
    #expect(book.map.chapterID(atCharacter: 4) == b)
    #expect(book.map.bookOffset(chapter: empty, offset: 0) == 3)
    #expect(book.map.bookOffset(chapter: empty, offset: 1) == nil)
    // The image of the picture chapter sits at its place and shows as a line between its separators.
    #expect(book.imagePlacements.map(\.offset) == [4])
    let shown = book.displayMap.decorate(NSAttributedString(string: book.projection.text)).string
    #expect(shown == "Aa\n\nMap\nBb")
}

@Test func aBookOfOneChapterAndOfNoneBehave() throws {
    let only = UUID()
    let one = try BookText(chapters: [chapter(only, [para("Only")])])
    #expect(one.projection.text == "Only")
    #expect(one.map.position(atBoundary: 4)?.entryID == only)
    let none = try BookText(chapters: [])
    #expect(none.projection.text.isEmpty && none.map.length == 0 && none.map.chapterIDs.isEmpty)
    #expect(none.map.position(atBoundary: 0) == nil)
    #expect(none.map.chapterID(atCharacter: 0) == nil)
}

@Test func surrogatePairsAndCombiningMarksAtChapterEdgesKeepTheirRanges() throws {
    let ids = (0..<4).map { _ in UUID() }
    let chapters = try zip(ids, unicodeEdges).map { try chapter($0, [para($1)]) }
    let book = try BookText(chapters: chapters)
    let whole = book.projection.text as NSString
    for (id, source) in zip(ids, unicodeEdges) {
        let local = NSRange(location: 0, length: (source as NSString).length)
        let inBook = try #require(book.map.bookRange(chapter: id, range: local))
        #expect(whole.substring(with: inBook) == source)
        let back = try #require(book.map.chapterRange(of: inBook))
        #expect(back.entryID == id && back.range == local)
        // The first and last grapheme of the chapter, as the reader selects them.
        let characters = Array(source)
        for piece in [String(characters.first!), String(characters.last!)] {
            let r = (source as NSString).range(of: piece, options: [.backwards])
            let shifted = try #require(book.map.bookRange(chapter: id, range: r))
            #expect(whole.substring(with: shifted) == piece)
            #expect(book.map.chapterRange(of: shifted)?.range == r)
        }
    }
}

// MARK: - Images and styles

@Test func imagesAndBlockStylesAreShiftedByTheirChapterStart() throws {
    let a = UUID()
    let b = UUID()
    let c = UUID()
    let first = try chapter(a, [para("Before 😀"), image("Pic A"), para("After")])
    let second = try chapter(
        b,
        [
            Block(content: .heading(level: 2, inlines: [.text(TextRun("Head"))])), para("Body"), image(nil),
        ])
    let third = try chapter(c, [image("Opening"), para("Text")])
    let book = try BookText(chapters: [first, second, third])
    let map = book.map

    let starts = [a, b, c].map { map.bookRange(of: $0)!.location }
    let sources = [first, second, third].map { $0.content! }
    #expect(
        book.imagePlacements.map(\.offset)
            == zip(starts, sources).flatMap { start, source in source.imagePlacements.map { $0.offset + start } })
    #expect(book.imagePlacements.map(\.label) == ["Pic A", "Image", "Opening"])
    #expect(
        book.blockStyles.map(\.range)
            == zip(starts, sources).flatMap { start, source in
                source.blockStyles.map { NSRange(location: $0.range.location + start, length: $0.range.length) }
            })
    // Every style covers the same text it did in its chapter.
    let whole = book.projection.text as NSString
    for (start, source) in zip(starts, sources) {
        for style in source.blockStyles {
            let shifted = NSRange(location: style.range.location + start, length: style.range.length)
            #expect(whole.substring(with: shifted) == (source.projection.text as NSString).substring(with: style.range))
        }
    }
    #expect(book.blockStyles.contains { $0.role == .heading(level: 2) })
}

@Test func imageLinesAreInsertedWhereTheChapterAloneWouldHaveThem() throws {
    let chapters = try [
        chapter([para("Aa"), image("Pic A")]), chapter([image("Opening"), para("Text")]), chapter([para("Zz")]),
    ]
    let book = try BookText(chapters: chapters)
    let shown = book.displayMap.decorate(NSAttributedString(string: book.projection.text)).string
    #expect(shown == "Aa\nPic A\nOpening\nText\nZz")
    // Each chapter on its own, joined: the same text.
    let alone = chapters.map { chapter -> String in
        let content = chapter.content!
        return DisplayMap(content.imagePlacements, textLength: content.projection.text.utf16.count)
            .decorate(NSAttributedString(string: content.projection.text)).string
    }
    #expect(shown == alone.joined(separator: BookText.separator))
    // A chapter-local offset survives the display.
    let map = book.displayMap
    for offset in 0...book.projection.text.utf16.count {
        #expect(map.projectionOffset(map.displayOffset(offset)) == offset)
    }
}

// MARK: - Building and the cache

@MainActor
private func importedBook() async throws -> (Folder, ImportedLibrary) {
    let library = try ImportedLibrary()
    var epub = TestEPUB.standard()
    epub.chapter("aux.xhtml", "<p>Auxiliary.</p>", linear: false)
    epub.chapter("three.xhtml", "<h1>Three</h1><p>Third 😀 text.</p>")
    return (try await library.importBook(epub), library)
}

@MainActor
@Test func theBookTextHoldsPrimaryChaptersInReadingOrderAndNoAuxiliaryOnes() async throws {
    let (folder, library) = try await importedBook()
    defer { library.cleanUp() }
    let cache = BookTextCache()
    let book = try await BookTextBuilder.bookText(for: folder, cache: cache)
    let ordered = folder.entries.filter(\.isPrimary).inLibraryOrder()
    #expect(ordered.count == 3 && folder.entries.count == 4)
    #expect(book.map.chapterIDs == ordered.map(\.id))
    #expect(book.projection.text == ordered.map { $0.projection.text }.joined(separator: BookText.separator))
    let auxiliary = try #require(folder.entries.first { !$0.isPrimary })
    #expect(book.map.bookRange(of: auxiliary.id) == nil && !book.projection.text.contains("Auxiliary"))
    // The chapter's own derived data, shifted.
    let first = try #require(ordered.first)
    #expect(book.imagePlacements.map(\.label) == first.imagePlacements.map(\.label))
    #expect(book.map.identity(of: first.id) == first.projection.identity)
    #expect(!book.hasPlaceholder)
    // Matches what the chapters' own readers see at every chapter's start and end.
    for entry in ordered {
        let length = entry.projection.text.utf16.count
        let range = try #require(book.map.bookRange(of: entry.id))
        #expect(range.length == length)
        #expect((book.projection.text as NSString).substring(with: range) == entry.projection.text)
    }
}

@MainActor
@Test func buildingABookTextLeavesTheChapterCachesAlone() async throws {
    // Text no other test has, so that nothing else can have filled the shared caches with these chapters.
    let library = try ImportedLibrary()
    defer { library.cleanUp() }
    var epub = TestEPUB()
    for name in ["a", "b", "c"] { epub.chapter("\(name).xhtml", "<p>Unique \(UUID().uuidString) \(name)</p>") }
    let folder = try await library.importBook(epub)
    let entries = BookTextBuilder.readingOrder(of: folder)
    #expect(entries.count == 3)
    // Import and the checks above may have read them: start from empty caches for these hashes only.
    ChapterDocumentCache.shared.removeAll()
    ProjectionCache.shared.removeAll()
    var cachedDocuments = 0
    var cachedProjections = 0
    let book = try await BookTextBuilder.bookText(for: folder, cache: BookTextCache())
    #expect(book.map.chapterIDs.count == 3)
    for entry in entries {
        let hash = try #require(entry.documentHash)
        struct Probe: Error {}
        // A cached value is returned without calling the closure; a miss calls it, and the throw leaves the cache empty.
        if (try? ChapterDocumentCache.shared.document(hash: hash) { throw Probe() }) != nil { cachedDocuments += 1 }
        var built = false
        _ = ProjectionCache.shared.projection(
            for: .init(kind: .document, scope: .main, contentHash: hash, version: TextProjection.version)
        ) {
            built = true
            return .emptyProjection
        }
        if !built { cachedProjections += 1 }
    }
    #expect(cachedDocuments == 0)
    #expect(cachedProjections == 0)
}

@MainActor
@Test func theKeyChangesWithAChapterDocumentOrTheOrder() async throws {
    let (folder, library) = try await importedBook()
    defer { library.cleanUp() }
    let entries = BookTextBuilder.readingOrder(of: folder)
    let key = BookTextBuilder.key(for: folder, chapters: entries)
    #expect(key == BookTextBuilder.key(for: folder, chapters: entries))

    let changed = try #require(entries.last)
    let before = changed.documentHash
    changed.documentHash = "another"
    #expect(BookTextBuilder.key(for: folder, chapters: entries) != key)
    changed.documentHash = before
    #expect(BookTextBuilder.key(for: folder, chapters: entries) == key)

    let a = try #require(entries.first)
    let swappedOrder = a.sortOrder
    a.sortOrder = entries.last!.sortOrder + 1
    let reordered = BookTextBuilder.readingOrder(of: folder)
    #expect(reordered.map(\.id) != entries.map(\.id))
    #expect(BookTextBuilder.key(for: folder, chapters: reordered) != key)
    a.sortOrder = swappedOrder

    var otherVersion = key
    otherVersion.projectionVersion += 1
    #expect(otherVersion != key)
    var otherFolder = key
    otherFolder.folderID = UUID()
    #expect(otherFolder != key)
}

@MainActor
@Test func aBookTextIsCachedUntilTheBookChanges() async throws {
    let (folder, library) = try await importedBook()
    defer { library.cleanUp() }
    let cache = BookTextCache()
    let key = BookTextBuilder.key(for: folder, chapters: BookTextBuilder.readingOrder(of: folder))
    #expect(cache.bookText(for: key) == nil)
    let first = try await BookTextBuilder.bookText(for: folder, cache: cache)
    #expect(cache.bookText(for: key)?.projection == first.projection)
    var other = key
    other.folderID = UUID()
    #expect(cache.bookText(for: other) == nil)
}

@MainActor
@Test func aBookTextWithAPlaceholderIsNeverCachedAndTheNextBuildSeesTheRepairedDocument() async throws {
    let (folder, library) = try await importedBook()
    defer { library.cleanUp() }
    let cache = BookTextCache()
    let entries = BookTextBuilder.readingOrder(of: folder)
    let key = BookTextBuilder.key(for: folder, chapters: entries)
    let damaged = entries[1]
    let content = try #require(damaged.content)
    let good = try #require(content.document)

    // The same hash, other bytes: the document does not match what the entry recorded.
    content.document = Data("damaged".utf8)
    ChapterDocumentCache.shared.removeAll()
    let broken = try await BookTextBuilder.bookText(for: folder, cache: cache)
    #expect(broken.hasPlaceholder)
    #expect(broken.map.placeholderRange(of: damaged.id) != nil)
    #expect(broken.map.chapterIDs == entries.map(\.id).filter { $0 != damaged.id })
    #expect(broken.projection.text.contains(BookText.placeholder))
    #expect(cache.bookText(for: key) == nil)

    // The document arrives with the hash the key already names.
    content.document = good
    ChapterDocumentCache.shared.removeAll()
    let repaired = try await BookTextBuilder.bookText(for: folder, cache: cache)
    #expect(!repaired.hasPlaceholder && !repaired.projection.text.contains(BookText.placeholder))
    #expect(repaired.map.chapterIDs == entries.map(\.id))
    #expect(cache.bookText(for: key) != nil)

    // Once cached, a later damage shows only after the key changes: the cache answers for the same key.
    let again = try await BookTextBuilder.bookText(for: folder, cache: cache)
    #expect(again.projection == repaired.projection)
}

@Test func aMissingDocumentIsAnUnreadableChapter() throws {
    let id = UUID()
    #expect(BookTextBuilder.chapter(from: .init(entryID: id, documentHash: nil, document: nil)).content == nil)
    let data = Data("not a document".utf8)
    #expect(
        BookTextBuilder.chapter(from: .init(entryID: id, documentHash: FileHashing.sha256(data: data), document: data))
            .content == nil)
    #expect(BookTextBuilder.chapter(from: .init(entryID: id, documentHash: "x", document: data)).content == nil)
}
