import BookImport
import Foundation
import SwiftData
import Testing

@testable import Koro
@testable import KoroLibrary

// MARK: - Progress

@Test func progressIsWeightedByTheRenderedTextLengthOfEachChapter() {
    let progress = ReadProgress.weighted([
        ChapterProgress(length: 100, fraction: 1),
        ChapterProgress(length: 300, fraction: 0),
    ])

    #expect(progress == 0.25)
}

@Test func aChapterOfUnknownLengthWeighsNothingAndAnEmptyBookIsNotRead() {
    #expect(
        ReadProgress.weighted([ChapterProgress(length: nil, fraction: 1), ChapterProgress(length: 50, fraction: 0.5)])
            == 0.5)
    #expect(ReadProgress.weighted([]) == 0)
    #expect(ReadProgress.weighted([ChapterProgress(length: 0, fraction: 1)]) == 0)
}

@MainActor
@Test func aChapterIsReadAsFarAsItsPlaceAndFinishedMeansAllOfIt() throws {
    let context = try bookContext()
    let folder = Folder(name: "Podcast")
    context.insert(folder)
    let text = String(repeating: "x", count: 100)
    let half = Entry(title: "Half", body: text, sortOrder: 0, folder: folder)
    let done = Entry(title: "Done", body: text, sortOrder: 1, folder: folder)
    let untouched = Entry(title: "Untouched", body: text, sortOrder: 2, folder: folder)
    for entry in [half, done, untouched] {
        context.insert(entry)
        entry.renderedTextLength = 100
    }
    half.recordReadingPlace(offset: 50)
    done.markFinished()

    #expect(half.readFraction == 0.5)
    #expect(done.readFraction == 1)
    #expect(untouched.readFraction == 0)
    #expect(folder.bookProgress == 0.5)
}

// MARK: - Resume

@MainActor
@Test func resumeOpensTheChapterOfTheReadingPlaceAndOtherwiseTheFirst() throws {
    let library = try BookLibrary(chapters: [.audio, .audio, .audio])
    defer { library.cleanUp() }
    let (folder, entries) = (library.folder, library.entries)

    #expect(folder.resumeEntry?.id == entries[0].id)

    folder.setReadingPlace(chapter: entries[2], offset: 2)
    #expect(folder.resumeEntry?.id == entries[2].id)
    #expect(folder.placeResolution == .place(chapter: entries[2].id, offset: 2))

    // A chapter whose text is not the one the place was made in opens at its start.
    entries[2].body = "another text"
    entries[2].recordBodyIdentity()
    #expect(folder.resumeEntry?.id == entries[2].id)
    #expect(folder.placeResolution == .chapterStart(entries[2].id))

    // A place whose chapter is gone opens the book's start.
    folder.readingEntryID = UUID()
    #expect(folder.resumeEntry?.id == entries[0].id)
    #expect(folder.placeResolution == .bookStart)
}

@MainActor
@Test func aCollectionStillResumesTheEntryLastPlayedOrRead() throws {
    let library = try BookLibrary(chapters: [.audio, .audio], kind: .collection)
    defer { library.cleanUp() }
    let (folder, entries) = (library.folder, library.entries)

    folder.setLastEntry(entries[1].id)
    #expect(folder.resumeEntry?.id == entries[1].id)
    folder.setLastEntry(UUID())
    #expect(folder.resumeEntry?.id == entries[0].id)
}

@MainActor
@Test func aBooksResumeIsItsReadingPlaceNotTheLastEntryAndPlaybackMovesIt() async throws {
    let library = try BookLibrary(chapters: [.audio, .audio, .audio])
    defer { library.cleanUp() }
    let (session, folder, entries) = (library.session, library.folder, library.entries)

    // Reading is not played: noting it does not touch the folder.
    session.noteReading(entries[2])
    #expect(folder.lastEntryID == nil)

    session.play(entries[0].id)
    #expect(folder.readingPlace?.entryID == entries[0].id)
    try await library.endCurrentItem()

    // Playback moved on to the second chapter: the place follows it, wherever the user reads.
    #expect(session.entryID == entries[1].id)
    #expect(folder.resumeEntry?.id == entries[1].id)
    #expect(folder.lastEntryID == nil)
}

// MARK: - Contents

@Test func aContentsTargetOnAMissingChapterIsSkippedAndItsChildrenStay() {
    let (one, two, gone) = (UUID(), UUID(), UUID())
    let items = [
        BookContentsItem(label: "One", entryID: one),
        BookContentsItem(label: "Part", entryID: gone, children: [BookContentsItem(label: "Two", entryID: two)]),
        BookContentsItem(label: "Lost", entryID: gone),
    ]

    let nodes = BookContents.nodes(items, chapters: [one, two])

    #expect(nodes?.map(\.label) == ["One", "Part"])
    #expect(nodes?[1].entryID == nil)
    #expect(nodes?[1].children.first?.entryID == two)
}

@Test func contentsWithNoTargetThatResolvesAreUnusable() {
    let items = [BookContentsItem(label: "Lost", entryID: UUID()), BookContentsItem(label: "Heading")]

    #expect(BookContents.nodes(items, chapters: [UUID()]) == nil)
    #expect(BookContents.nodes([], chapters: [UUID()]) == nil)
}

@Test func anAnchorOpensItsPlaceAndAMissingAnchorOpensTheStartOfTheChapter() throws {
    let projection = try TextProjection(text: "Intro\n\nBody text", anchors: ["mid": 7, "top": 0])

    #expect(BookContents.offset(of: "mid", in: projection) == 7)
    #expect(BookContents.openingRange(at: 7, in: projection) == NSRange(location: 7, length: 1))
    #expect(BookContents.offset(of: "gone", in: projection) == nil)
    #expect(BookContents.offset(of: nil, in: projection) == nil)
    #expect(BookContents.offset(of: "top", in: projection) == nil)
    #expect(BookContents.openingRange(at: nil, in: projection) == nil)
}

@MainActor
@Test func theBookScreenReadsContentsOnlyFromTheManifestAndFallsBackWithoutOne() throws {
    let context = try bookContext()
    let folder = Folder(name: "Book")
    folder.kind = .book
    context.insert(folder)

    // A folder without a manifest has no contents: the chapter list is all there is.
    #expect(BookContents.items(in: folder.bookManifest).isEmpty)
    #expect(BookContents.nodes(BookContents.items(in: folder.bookManifest), chapters: [UUID()]) == nil)

    let target = UUID()
    let manifest = BookManifest(
        contents: try JSONEncoder().encode([BookContentsItem(label: "A", entryID: target, anchor: "x")]),
        importerVersion: 1)
    context.insert(manifest)
    folder.bookManifest = manifest

    let nodes = BookContents.nodes(BookContents.items(in: folder.bookManifest), chapters: [target])
    #expect(nodes?.first?.anchor == "x")

    manifest.contents = Data("not json".utf8)
    #expect(BookContents.items(in: manifest).isEmpty)
}

// MARK: - Imported books

@MainActor
@Test func anImportedBookPlaysContinuouslyByDefault() async throws {
    let library = try ImportedLibrary()
    defer { library.cleanUp() }

    let folder = try await library.importBook()

    #expect(folder.continuousPlayback)
    #expect(folder.kind == .book)
}

// MARK: - Support

@MainActor
func bookContext() throws -> ModelContext {
    ModelContext(
        try ModelContainer(
            for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
}

/// Imports a test EPUB into an in-memory store and a temporary `Books` directory.
@MainActor
struct ImportedLibrary {
    let context: ModelContext
    let storage: BookStorage

    init() throws {
        context = try bookContext()
        storage = BookStorage(
            root: FileManager.default.temporaryDirectory.appending(path: "Books-\(UUID().uuidString)"))
    }

    func cleanUp() { try? FileManager.default.removeItem(at: storage.root) }

    func importBook(_ epub: TestEPUB = .standard()) async throws -> Folder {
        let url = try epub.write()
        defer { try? FileManager.default.removeItem(at: url) }
        let outcome = try await BookImportService.importBook(from: url, into: context, storage: storage)
        let id = outcome.folderID
        return try #require(try context.fetch(FetchDescriptor<Folder>(predicate: #Predicate { $0.id == id })).first)
    }
}
