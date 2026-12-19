import BookImport
import Foundation
import SwiftData

// The text of a whole book for the continuous reader (docs/books-continuous-reading.md, decisions 3–5 and step 2).
// It lives in memory only: no model, no stored format, no version. Every coordinate that leaves the reader is a
// chapter's own, so `BookTextMap` is the one place that converts between the two.

/// One chapter of a book as `BookText` takes it.
nonisolated struct BookChapter: Sendable {
    /// What a readable chapter brings: its text and everything derived from it, all in the chapter's own offsets.
    nonisolated struct Readable: Sendable {
        var identity: TextIdentity
        var projection: TextProjection
        var imagePlacements: [ImagePlacement]
        var blockStyles: [ReaderBlockStyle]
    }

    var entryID: UUID
    /// Nil for a chapter whose document cannot be read: the book shows a placeholder paragraph in its place.
    var content: Readable?
}

/// Where each piece of the book text lies. The text is a row of segments (a readable chapter or a placeholder) with
/// one separator character between neighbours; the separator belongs to no chapter. A placeholder belongs to no
/// chapter either. Segment starts strictly increase, since a separator always sits between two segments.
nonisolated struct BookTextMap: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case chapter(TextIdentity)
        case placeholder
    }

    struct Segment: Equatable, Sendable {
        var start: Int
        var length: Int
        /// The chapter's entry; for a placeholder, the entry it stands for.
        var entryID: UUID
        var kind: Kind

        var end: Int { start + length }
        var range: NSRange { NSRange(location: start, length: length) }
        var isPlaceholder: Bool { kind == .placeholder }
    }

    let segments: [Segment]
    /// UTF-16 length of the whole book text.
    let length: Int
    private let indexByEntry: [UUID: Int]

    init(segments: [Segment], length: Int) {
        self.segments = segments
        self.length = length
        indexByEntry = Dictionary(
            segments.enumerated().map { ($1.entryID, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The readable chapters in reading order.
    var chapterIDs: [UUID] { segments.filter { !$0.isPlaceholder }.map(\.entryID) }

    // MARK: Book → chapter

    /// The segment whose start is the last one at or before `offset`.
    private func segmentIndex(startingAtOrBefore offset: Int) -> Int? {
        var low = 0
        var high = segments.count
        while low < high {
            let mid = (low + high) / 2
            if segments[mid].start <= offset { low = mid + 1 } else { high = mid }
        }
        return low > 0 ? low - 1 : nil
    }

    /// The chapter holding the boundary at `offset` (a caret, or either end of a range) and the boundary's local
    /// offset. A chapter's start and end both belong to it: the separator between two chapters is one character wide,
    /// so no boundary belongs to two. Nil in a placeholder, and outside the text.
    func position(atBoundary offset: Int) -> (entryID: UUID, offset: Int)? {
        guard (0...length).contains(offset), let index = segmentIndex(startingAtOrBefore: offset) else { return nil }
        let segment = segments[index]
        guard offset <= segment.end, !segment.isPlaceholder else { return nil }
        return (segment.entryID, offset - segment.start)
    }

    /// The chapter the character at `offset` belongs to. A separator belongs to the chapter after it; nil for a
    /// placeholder, a separator before a placeholder and an offset outside the text.
    func chapterID(atCharacter offset: Int) -> UUID? {
        guard (0..<length).contains(offset), let index = segmentIndex(startingAtOrBefore: offset) else { return nil }
        let segment = segments[index]
        let owner = offset < segment.end ? segment : segments[index + 1]
        return owner.isPlaceholder ? nil : owner.entryID
    }

    /// A range of the book as a range of the one chapter it lies in. Nil when it crosses a boundary between
    /// segments, lies in a separator or a placeholder, or is outside the text.
    func chapterRange(of range: NSRange) -> (entryID: UUID, range: NSRange)? {
        guard range.location >= 0, range.length >= 0, range.location + range.length <= length,
            let start = position(atBoundary: range.location),
            let end = position(atBoundary: range.location + range.length), start.entryID == end.entryID
        else { return nil }
        return (start.entryID, NSRange(location: start.offset, length: end.offset - start.offset))
    }

    // MARK: Chapter → book

    private func chapterSegment(_ entryID: UUID) -> Segment? {
        guard let index = indexByEntry[entryID], !segments[index].isPlaceholder else { return nil }
        return segments[index]
    }

    /// The book offset of a chapter's local offset. Nil for a chapter that is not readable here or an offset
    /// outside it.
    func bookOffset(chapter entryID: UUID, offset: Int) -> Int? {
        guard let segment = chapterSegment(entryID), (0...segment.length).contains(offset) else { return nil }
        return segment.start + offset
    }

    /// A chapter's range as a range of the book. Nil for a chapter that is not readable here or a range outside it.
    func bookRange(chapter entryID: UUID, range: NSRange) -> NSRange? {
        guard let segment = chapterSegment(entryID), range.location >= 0, range.length >= 0,
            range.location + range.length <= segment.length
        else { return nil }
        return NSRange(location: segment.start + range.location, length: range.length)
    }

    /// The whole chapter in the book.
    func bookRange(of entryID: UUID) -> NSRange? {
        chapterSegment(entryID)?.range
    }

    /// The text identity the chapter was built from.
    func identity(of entryID: UUID) -> TextIdentity? {
        guard let segment = chapterSegment(entryID), case .chapter(let identity) = segment.kind else { return nil }
        return identity
    }

    /// The placeholder standing for an unreadable chapter.
    func placeholderRange(of entryID: UUID) -> NSRange? {
        guard let index = indexByEntry[entryID], segments[index].isPlaceholder else { return nil }
        return segments[index].range
    }
}

/// The text of a whole book: its readable chapters in reading order, joined by separators, with an unreadable
/// chapter as a placeholder paragraph. Everything is in book offsets; anchors stay in the chapters.
nonisolated struct BookText: Sendable {
    /// One paragraph break between neighbouring chapters. It belongs to no chapter.
    static let separator = "\n"
    /// What stands in place of a chapter whose document cannot be read. It belongs to no chapter.
    static let placeholder = "This chapter cannot be opened"

    /// The book's text and block and inline ranges. A node path starts with the index of its segment, so paths of
    /// different chapters never meet; they are not chapter paths and never leave the book text. Anchors are empty.
    let projection: TextProjection
    /// The chapters' image placements at book offsets.
    let imagePlacements: [ImagePlacement]
    /// The chapters' block styles at book offsets, and one for each placeholder.
    let blockStyles: [ReaderBlockStyle]
    let map: BookTextMap
    private let displayInsertions: [DisplayMap.Insertion]

    /// The book text holds a placeholder. Such a text is never cached (decision 5).
    var hasPlaceholder: Bool { map.segments.contains(where: \.isPlaceholder) }

    /// How the displayed text differs from the projection's. Each chapter's image lines are placed by that chapter's
    /// own rule and then shifted, so an image at a chapter's start reads like one at the start of a chapter on its
    /// own: its line comes first, followed by a break. `DisplayMap(imagePlacements, ...)` over the whole book would
    /// treat only the start of the book so.
    var displayMap: DisplayMap { DisplayMap(insertions: displayInsertions) }

    /// Throws only when a chapter's projection is not what `TextProjection` accepts; never for one it produced.
    init(chapters: [BookChapter]) throws {
        var text = ""
        var length = 0
        var blocks: [BlockRange] = []
        var inlines: [InlineRange] = []
        var placements: [ImagePlacement] = []
        var styles: [ReaderBlockStyle] = []
        var insertions: [DisplayMap.Insertion] = []
        var segments: [BookTextMap.Segment] = []

        for (index, chapter) in chapters.enumerated() {
            if index > 0 {
                text += Self.separator
                length += Self.separator.utf16.count
            }
            let start = length
            if let content = chapter.content {
                let source = content.projection
                let count = source.text.utf16.count
                text += source.text
                length += count
                func shifted(_ range: UTF16Range) -> UTF16Range {
                    UTF16Range(location: range.location + start, length: range.length)
                }
                blocks += source.blocks.map {
                    BlockRange(path: [index] + $0.path, kind: $0.kind, range: shifted($0.range))
                }
                inlines += source.inlines.map {
                    InlineRange(path: [index] + $0.path, kind: $0.kind, range: shifted($0.range), marks: $0.marks)
                }
                placements += content.imagePlacements.map {
                    var placement = $0
                    placement.offset += start
                    return placement
                }
                styles += content.blockStyles.map {
                    var style = $0
                    style.range.location += start
                    return style
                }
                insertions += DisplayMap(content.imagePlacements, textLength: count).insertions.map {
                    DisplayMap.Insertion(at: $0.at + start, text: $0.text)
                }
                segments.append(
                    BookTextMap.Segment(
                        start: start, length: count, entryID: chapter.entryID, kind: .chapter(content.identity)))
            } else {
                let count = Self.placeholder.utf16.count
                text += Self.placeholder
                length += count
                blocks.append(
                    BlockRange(path: [index, 0], kind: .paragraph, range: UTF16Range(location: start, length: count)))
                styles.append(
                    ReaderBlockStyle(range: NSRange(location: start, length: count), role: .paragraph, indents: []))
                segments.append(
                    BookTextMap.Segment(start: start, length: count, entryID: chapter.entryID, kind: .placeholder))
            }
        }

        projection = try TextProjection(text: text, blocks: blocks, inlines: inlines)
        imagePlacements = placements
        blockStyles = styles
        displayInsertions = insertions
        map = BookTextMap(segments: segments, length: length)
    }
}

// MARK: - Cache

/// The book text of the open book, kept while it is open. One book at a time; never stored.
nonisolated final class BookTextCache: @unchecked Sendable {
    struct Key: Hashable, Sendable {
        struct Chapter: Hashable, Sendable {
            var entryID: UUID
            var documentHash: String?
        }

        var folderID: UUID
        var projectionVersion: Int
        /// The primary chapters in reading order.
        var chapters: [Chapter]
    }

    static let shared = BookTextCache()

    private let lock = NSLock()
    private var held: (key: Key, text: BookText)?

    func bookText(for key: Key) -> BookText? {
        lock.lock()
        defer { lock.unlock() }
        return held?.key == key ? held?.text : nil
    }

    /// Keeps `text` for `key`, replacing the book held before. A text with a placeholder is never kept: the document
    /// of an unreadable chapter may arrive or be repaired with the hash the key already names.
    func store(_ text: BookText, for key: Key) {
        guard !text.hasPlaceholder else { return }
        lock.lock()
        defer { lock.unlock() }
        held = (key, text)
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        held = nil
    }
}

// MARK: - Building

/// A chapter as read on the main actor: the bytes to decode elsewhere.
nonisolated struct BookChapterSource: Sendable {
    var entryID: UUID
    var documentHash: String?
    var document: Data?
}

nonisolated enum BookTextBuilder {
    /// The book's primary chapters in reading order, the order of `NextEntry.readingNeighbours`. Auxiliary chapters
    /// are not part of the scroll: they open by a link or from the book screen, in a read-only sheet.
    @MainActor
    static func readingOrder(of folder: Folder) -> [Entry] {
        folder.entries.filter { !$0.isDeleted && $0.isPrimary }.inLibraryOrder()
    }

    @MainActor
    static func key(for folder: Folder, chapters: [Entry]) -> BookTextCache.Key {
        BookTextCache.Key(
            folderID: folder.id, projectionVersion: TextProjection.version,
            chapters: chapters.map { .init(entryID: $0.id, documentHash: $0.documentHash) })
    }

    /// The text of `folder`. Documents are read here, on the main actor; decoding and projecting run off it. The
    /// chapter document and projection caches are left as they are: a whole book would push out what the reader
    /// and the player keep. A hit of the book text cache skips all of it.
    @MainActor
    static func bookText(for folder: Folder, cache: BookTextCache = .shared) async throws -> BookText {
        let entries = readingOrder(of: folder)
        let key = key(for: folder, chapters: entries)
        if let cached = cache.bookText(for: key) { return cached }
        let sources = entries.map {
            BookChapterSource(
                entryID: $0.id, documentHash: $0.contentKind == .document ? $0.documentHash : nil,
                document: $0.contentKind == .document ? $0.content?.document : nil)
        }
        let interval = BooksPerf.begin("booktext.build")
        let text = try await Task.detached(priority: .userInitiated) { try build(from: sources) }.value
        interval.end("\(sources.count) chapters, \(text.projection.text.utf16.count) characters")
        try Task.checkCancellation()
        cache.store(text, for: key)
        return text
    }

    nonisolated static func build(from sources: [BookChapterSource]) throws -> BookText {
        try BookText(chapters: sources.map(chapter(from:)))
    }

    /// A chapter whose document is missing, altered or unreadable is an unreadable chapter, as for `Entry`.
    nonisolated static func chapter(from source: BookChapterSource) -> BookChapter {
        guard let data = source.document, let hash = source.documentHash, FileHashing.sha256(data: data) == hash,
            let document = try? DocumentCodec.decode(data), let projection = try? document.projection()
        else { return BookChapter(entryID: source.entryID, content: nil) }
        return BookChapter(
            entryID: source.entryID,
            content: BookChapter.Readable(
                identity: projection.identity, projection: projection,
                imagePlacements: document.imagePlacements(in: projection),
                blockStyles: ReaderBlockStyle.make(document: document, projection: projection)))
    }
}
