import BookImport
import Foundation
import SwiftData
import Testing

@testable import Koro

/// Imports into an in-memory store and a temporary `Books` directory.
@MainActor
private struct Library {
    let context: ModelContext
    let storage: BookStorage

    init() throws {
        context = ModelContext(
            try ModelContainer(
                for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
        storage = BookStorage(
            root: FileManager.default.temporaryDirectory.appending(path: "Books-\(UUID().uuidString)"))
    }

    func cleanUp() { try? FileManager.default.removeItem(at: storage.root) }

    func importBook(_ epub: TestEPUB = .standard(), hooks: BookImportHooks = BookImportHooks()) async throws
        -> BookImportOutcome
    {
        let url = try epub.write()
        defer { try? FileManager.default.removeItem(at: url) }
        return try await BookImportService.importBook(from: url, into: context, storage: storage, hooks: hooks)
    }

    var stagingNames: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: storage.staging.path)) ?? []
    }

    func folders() throws -> [Folder] { try context.fetch(FetchDescriptor<Folder>()) }
    func entries() throws -> [Entry] { try context.fetch(FetchDescriptor<Entry>()).inLibraryOrder() }
}

private struct Failure: Error {}

// MARK: - Import

@MainActor
@Test func importCreatesTheFolderManifestEntriesAndFilesInTheBooksDirectory() async throws {
    let library = try Library()
    defer { library.cleanUp() }
    let outcome = try await library.importBook()

    let folder = try #require(try library.folders().first)
    #expect(folder.id == outcome.folderID)
    #expect(folder.name == "Test Book")
    #expect(folder.kind == .book)
    #expect(folder.language == "en")
    #expect(folder.credits.map(\.name) == ["Ann Author"])
    let manifest = try #require(folder.bookManifest)
    #expect(manifest.sourceFormat == "epub")
    #expect(manifest.sourceFileName == "source.epub")

    let entries = try library.entries()
    #expect(entries.map(\.title) == ["One", "Two"])
    #expect(entries.allSatisfy { $0.contentKind == .document && $0.folder === folder })
    for entry in entries {
        let data = try #require(entry.content?.document)
        #expect(entry.documentHash == FileHashing.sha256(data: data))
        let projection = try entry.chapterDocument().projection()
        #expect(entry.renderedTextLength == projection.text.utf16.count)
        #expect(entry.textIdentity == projection.identity)
        #expect(entry.documentProblem == nil)
    }

    // Files: the source and each resource named by its hash, in the book's own directory, with no staging left.
    let directory = library.storage.directory(of: folder.id)
    let source = directory.appending(path: "source.epub")
    #expect(FileManager.default.fileExists(atPath: source.path))
    #expect(manifest.sourceHash == (try FileHashing.sha256(url: source)))
    let resources = try JSONDecoder().decode([BookResourceRef].self, from: try #require(manifest.resources))
    #expect(resources.count == 1)
    let image = directory.appending(path: resources[0].hash)
    #expect(try Data(contentsOf: image) == Data([1, 2, 3, 4, 5]))
    #expect(FileHashing.sha256(data: Data([1, 2, 3, 4, 5])) == resources[0].hash)
    #expect(library.stagingNames.isEmpty)
    #expect(!outcome.filesInStaging)
}

@MainActor
@Test func importReplacesTemporaryIDsWithEntryIDsInDocumentsContentsAndSourceReferences() async throws {
    var epub = TestEPUB.standard()
    epub.chapter("three.xhtml", "<p>Third.</p>", linear: false)
    let library = try Library()
    defer { library.cleanUp() }
    _ = try await library.importBook(epub)

    let entries = try library.entries()
    #expect(entries.count == 3)
    #expect(entries.map(\.isPrimary) == [true, true, false])
    let two = try #require(entries.first { $0.title == "Two" })

    // A link to another chapter and a note reference into one name the entry's UUID.
    var targets: [AnyHashable] = []
    try entries[0].chapterDocument().forEachTargetForTests { targets.append($0) }
    #expect(targets.contains("entry \(two.id.uuidString)"))
    #expect(targets.contains("qualified \(two.id.uuidString)"))
    #expect(!targets.contains { "\($0)".contains("c2") })

    // No temporary chapter ID is left in any document.
    for entry in entries {
        let json = String(decoding: try #require(entry.content?.document), as: UTF8.self)
        #expect(!json.contains("\"c1\"") && !json.contains("\"c2\"") && !json.contains("\"c3\""))
    }

    // Source references stay with their chapter and keep the source path.
    let refs = try JSONDecoder().decode([BookSourceRef].self, from: try #require(entries[1].sourceRefs))
    #expect(refs.contains { $0.path == "OEBPS/two.xhtml" })
    #expect(refs.contains { $0.fragment == "n7" && $0.anchor != nil })
}

@MainActor
@Test func importedBookContentsPointAtEntryIDs() async throws {
    let items = BookImportService.convert(
        [
            ContentsItem(label: "A", target: ContentsTarget(chapter: "c1", anchor: "x")),
            ContentsItem(
                label: "Group", children: [ContentsItem(label: "B", target: ContentsTarget(chapter: "c2"))]),
            ContentsItem(label: "Gone", target: ContentsTarget(chapter: "c9")),
        ],
        entryIDs: [
            "c1": UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            "c2": UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
        ])
    #expect(items[0].entryID?.uuidString == "00000000-0000-0000-0000-000000000001" && items[0].anchor == "x")
    #expect(items[1].entryID == nil && items[1].children[0].entryID?.uuidString.hasSuffix("2") == true)
    #expect(items[2].entryID == nil && items[2].label == "Gone")
}

// MARK: - Atomicity

@MainActor
@Test func aCancelledImportLeavesNoBookAndNoStagingDirectory() async throws {
    let library = try Library()
    defer { library.cleanUp() }
    let url = try TestEPUB.standard().write()
    defer { try? FileManager.default.removeItem(at: url) }
    let task = Task { @MainActor in
        try await BookImportService.importBook(from: url, into: library.context, storage: library.storage)
    }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(try library.folders().isEmpty && library.entries().isEmpty)
    #expect(library.stagingNames.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: library.storage.root.appending(path: "Books").path))
}

@MainActor
@Test func anUnreadableFileFailsWithItsMessageAndLeavesNothing() async throws {
    let library = try Library()
    defer { library.cleanUp() }
    let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).epub")
    try Data("not a zip".utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    do {
        _ = try await BookImportService.importBook(from: url, into: library.context, storage: library.storage)
        Issue.record("expected an error")
    } catch let error as ImportError {
        #expect(error.localizedDescription.contains("not a readable EPUB"))
    }
    #expect(try library.folders().isEmpty)
    #expect(library.stagingNames.isEmpty)
}

@MainActor
@Test func aFailedSaveRemovesStagingAndRollsTheModelsBack() async throws {
    let library = try Library()
    defer { library.cleanUp() }
    var hooks = BookImportHooks()
    hooks.save = { _ in throw Failure() }
    await #expect(throws: Failure.self) { _ = try await library.importBook(hooks: hooks) }
    #expect(try library.folders().isEmpty)
    #expect(try library.entries().isEmpty)
    #expect(try library.context.fetch(FetchDescriptor<BookManifest>()).isEmpty)
    #expect(try library.context.fetch(FetchDescriptor<EntryContent>()).isEmpty)
    #expect(library.stagingNames.isEmpty)
}

@MainActor
@Test func aFailureJustBeforeTheSaveRemovesStagingToo() async throws {
    let library = try Library()
    defer { library.cleanUp() }
    var hooks = BookImportHooks()
    hooks.beforeSave = { throw Failure() }
    await #expect(throws: Failure.self) { _ = try await library.importBook(hooks: hooks) }
    #expect(try library.folders().isEmpty)
    #expect(library.stagingNames.isEmpty)
}

@MainActor
@Test func aFailedRenameAfterTheSaveKeepsStagingAndTheBookReadsFromIt() async throws {
    let library = try Library()
    defer { library.cleanUp() }
    var hooks = BookImportHooks()
    hooks.move = { _, _ in throw Failure() }
    let outcome = try await library.importBook(hooks: hooks)

    #expect(outcome.filesInStaging)
    let folder = try #require(try library.folders().first)
    #expect(library.stagingNames == [folder.id.uuidString])
    #expect(!FileManager.default.fileExists(atPath: library.storage.directory(of: folder.id).path))
    let manifest = try #require(folder.bookManifest)
    let resources = try JSONDecoder().decode([BookResourceRef].self, from: try #require(manifest.resources))
    let found = try #require(library.storage.file(named: resources[0].hash, of: folder.id))
    #expect(found.path.contains("Staging"))
    #expect(try library.entries().count == 2)
}

// MARK: - Staging at launch

@MainActor
@Test func launchFinishesTheRenameOfAnImportThatCommitted() async throws {
    let library = try Library()
    defer { library.cleanUp() }
    var hooks = BookImportHooks()
    hooks.move = { _, _ in throw Failure() }
    let outcome = try await library.importBook(hooks: hooks)

    let result = try library.storage.resolveStaging(in: library.context)
    #expect(result.completed == [outcome.folderID])
    #expect(result.failed.isEmpty && result.removed.isEmpty)
    #expect(library.stagingNames.isEmpty)
    let source = library.storage.directory(of: outcome.folderID).appending(path: "source.epub")
    #expect(FileManager.default.fileExists(atPath: source.path))
}

@MainActor
@Test func launchRemovesAnImportThatNeverCommittedAndNothingElse() throws {
    let library = try Library()
    defer { library.cleanUp() }
    let fm = FileManager.default
    let orphan = UUID().uuidString
    let books = library.storage.root
    try fm.createDirectory(at: library.storage.staging.appending(path: orphan), withIntermediateDirectories: true)
    try Data([1]).write(to: library.storage.staging.appending(path: orphan).appending(path: "source.epub"))
    // A finished book's directory and a stray file beside Staging are never touched.
    let finished = books.appending(path: UUID().uuidString)
    try fm.createDirectory(at: finished, withIntermediateDirectories: true)
    try Data([2]).write(to: finished.appending(path: "keep"))
    try Data([3]).write(to: books.appending(path: "stray.txt"))

    let result = try library.storage.resolveStaging(in: library.context)
    #expect(result.removed == [orphan])
    #expect(library.stagingNames.isEmpty)
    #expect(fm.fileExists(atPath: finished.appending(path: "keep").path))
    #expect(fm.fileExists(atPath: books.appending(path: "stray.txt").path))
}

@MainActor
@Test func aRenameThatFailsAgainAtLaunchKeepsTheStagingDirectory() async throws {
    let library = try Library()
    defer { library.cleanUp() }
    var hooks = BookImportHooks()
    hooks.move = { _, _ in throw Failure() }
    let outcome = try await library.importBook(hooks: hooks)
    let result = try library.storage.resolveStaging(in: library.context, move: { _, _ in throw Failure() })
    #expect(result.failed == [outcome.folderID])
    #expect(library.stagingNames == [outcome.folderID.uuidString])
}

// MARK: - Reading

@MainActor
@Test func aChapterWhoseDocumentIsDamagedShowsAnErrorAndTheOthersOpen() async throws {
    let library = try Library()
    defer { library.cleanUp() }
    _ = try await library.importBook()
    ChapterDocumentCache.shared.removeAll()
    let entries = try library.entries()
    #expect(entries.allSatisfy { $0.documentProblem == nil })

    // Bytes that no longer match the recorded hash. (The cache is keyed by hash: a chapter already read stays read.)
    ChapterDocumentCache.shared.removeAll()
    entries[0].content?.document = Data("{}".utf8)
    #expect(entries[0].documentProblem == ChapterDocumentError.hashMismatch.errorDescription)
    // Bytes that match their hash but are not a document.
    let garbage = Data("not json".utf8)
    entries[0].content?.document = garbage
    entries[0].documentHash = FileHashing.sha256(data: garbage)
    #expect(entries[0].documentProblem != nil)
    #expect(entries[0].projection.text.isEmpty)
    // A document of another schema version is reported, never reinterpreted.
    let future = Data(#"{"version":99}"#.utf8)
    entries[0].content?.document = future
    entries[0].documentHash = FileHashing.sha256(data: future)
    #expect(entries[0].documentProblem?.contains("99") == true)
    // Missing content.
    entries[0].content = nil
    #expect(entries[0].documentProblem == ChapterDocumentError.missing.errorDescription)

    #expect(entries[1].documentProblem == nil)
    #expect(entries[1].projection.text.contains("Second chapter text."))
}

@MainActor
@Test func aNoteReferenceOpensItsTextFromTheSameChapterAndFromAnother() async throws {
    let library = try Library()
    defer { library.cleanUp() }
    _ = try await library.importBook()
    let first = try #require(try library.entries().first)
    let projection = first.projection
    let refs = projection.inlines.filter { $0.kind == .noteRef }
    #expect(refs.count == 2)

    let local = try #require(TappedNoteReference(at: refs[0].range.location, in: first))
    #expect(local.reference.label == "1")
    #expect(
        NoteReferenceText.resolve(local.reference, in: try first.chapterDocument(), context: library.context)
            == "The local note.")

    // The second reference leads into the other chapter.
    let far = try #require(TappedNoteReference(at: refs[1].range.location, in: first))
    #expect(far.reference.label == "7")
    #expect(
        NoteReferenceText.resolve(far.reference, in: try first.chapterDocument(), context: library.context)
            == "Seven is here.")

    // A tap on ordinary text finds no reference, so the reader does what it did before.
    #expect(TappedNoteReference(at: 0, in: first) == nil)
}

@MainActor
@Test func theProjectionOfAnImportedChapterIsItsHeadingsAndParagraphsInReadingOrder() async throws {
    let library = try Library()
    defer { library.cleanUp() }
    _ = try await library.importBook()
    let first = try #require(try library.entries().first)
    let projection = first.projection
    #expect(projection.text.hasPrefix("One\nLocal1 and far7."))
    #expect(projection.blocks.contains { $0.kind == .heading })
    // The image keeps its place in the structure; the reader shows no pixels in this step.
    #expect(projection.blocks.contains { $0.kind == .image })
}

// MARK: - Protection

@MainActor
@Test func protectionFollowsTheManifestNotTheKind() async throws {
    let library = try Library()
    defer { library.cleanUp() }
    _ = try await library.importBook()
    let book = try #require(try library.folders().first)
    #expect(book.protectsStructure)

    // An imported book shown as a folder keeps its protection and its read-only chapters.
    book.kind = .collection
    #expect(book.protectsStructure)
    #expect(try library.entries().allSatisfy { $0.isReadOnly && $0.isInImportedBook })

    // An ordinary folder turned into a book has no manifest and stays editable.
    let ordinary = Folder(name: "Mine")
    ordinary.kind = .book
    let entry = Entry(title: "E", body: "text", folder: ordinary)
    library.context.insert(ordinary)
    library.context.insert(entry)
    #expect(!ordinary.protectsStructure)
    #expect(!entry.isReadOnly && !entry.isInImportedBook)
}

@MainActor
@Test func deletingABookRemovesItsFilesManifestAndEntriesWithoutTombstones() async throws {
    let library = try Library()
    defer { library.cleanUp() }
    UserDefaults.standard.set(true, forKey: "koro.hasEverPaired")
    defer { UserDefaults.standard.removeObject(forKey: "koro.hasEverPaired") }
    let outcome = try await library.importBook()
    let folder = try #require(try library.folders().first)
    try DeletionService.delete(folder, in: library.context, books: library.storage)

    #expect(try library.folders().isEmpty && library.entries().isEmpty)
    #expect(try library.context.fetch(FetchDescriptor<BookManifest>()).isEmpty)
    #expect(try library.context.fetch(FetchDescriptor<EntryContent>()).isEmpty)
    #expect(try library.context.fetch(FetchDescriptor<Tombstone>()).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: library.storage.directory(of: outcome.folderID).path))
}

// MARK: - Sync and backup leave books out

@MainActor
@Test func booksAreAbsentFromTheSyncManifestAndOrdinaryFoldersStay() async throws {
    let library = try Library()
    defer { library.cleanUp() }
    _ = try await library.importBook()
    let ordinary = Folder(name: "Mine")
    let entry = Entry(title: "E", body: "text", folder: ordinary)
    let note = Note(entryId: entry.id, quote: "text", range: NSRange(location: 0, length: 4))
    library.context.insert(ordinary)
    library.context.insert(entry)
    library.context.insert(note)
    let bookEntry = try #require(try library.entries().first { $0.isInImportedBook })
    library.context.insert(Note(entryId: bookEntry.id, quote: "One", range: NSRange(location: 0, length: 3)))
    try library.context.save()

    let manifest = try #require(SyncManifest.build(from: library.context))
    #expect(manifest.folders.map(\.id) == [ordinary.id])
    #expect(manifest.entries.map(\.id) == [entry.id])
    #expect(manifest.notes?.map(\.entryId) == [entry.id])
}

@MainActor
@Test func aPeersRecordsNeverReachABook() async throws {
    let library = try Library()
    defer { library.cleanUp() }
    _ = try await library.importBook()
    let book = try #require(try library.folders().first)
    let bookEntry = try #require(try library.entries().first)
    let books = try BookExclusion(in: library.context)
    #expect(books.folders == [book.id] && books.entries.count == 2)

    let date = Date.now
    let folderRecord = SyncManifest.FolderRecord(
        id: book.id, name: "Hijacked", createdAt: date, version: 99, observedVersion: 99, updatedAt: date,
        iconName: "x", coverImageName: nil, coverHash: nil, sortOrder: 0, continuousPlayback: true)
    func entryRecord(id: UUID, folder: UUID?) -> SyncManifest.EntryRecord {
        SyncManifest.EntryRecord(
            id: id, folderId: folder, title: "T", createdAt: date, version: 99, observedVersion: 99, updatedAt: date,
            sortOrder: 0, fileSize: nil, audioHash: nil, tokensHash: nil, importedAudio: nil, bodyHash: nil,
            lastPosition: nil, lastPositionUpdatedAt: nil)
    }
    let other = UUID()
    let remote = SyncManifest(
        folders: [folderRecord],
        entries: [
            entryRecord(id: bookEntry.id, folder: book.id), entryRecord(id: other, folder: book.id),
            entryRecord(id: UUID(), folder: nil),
        ],
        tombstones: [SyncManifest.TombstoneRecord(id: book.id, entityType: "folder", version: 99, deletedAt: date)],
        notes: [])
    let filtered = remote.withoutBooks(books)
    #expect(filtered.folders.isEmpty)
    #expect(filtered.entries.count == 1 && filtered.entries[0].folderId == nil)
    #expect(filtered.tombstones.isEmpty)
}

@MainActor
@Test func aBackupHoldsNoBookAndItsRestoreLeavesBooksAlone() async throws {
    let fm = FileManager.default
    let library = try Library()
    defer { library.cleanUp() }
    _ = try await library.importBook()
    let ordinary = Folder(name: "Mine")
    let entry = Entry(title: "E", body: "text", folder: ordinary)
    library.context.insert(ordinary)
    library.context.insert(entry)
    let bookEntry = try #require(try library.entries().first { $0.isInImportedBook })
    library.context.insert(Note(entryId: bookEntry.id, quote: "One", range: NSRange(location: 0, length: 3)))
    try library.context.save()

    let prepared = try BackupManager.shared.prepareBackup(modelContext: library.context)
    let archive = try await BackupManager.writeArchive(prepared)
    defer { try? fm.removeItem(at: archive) }

    // Restored into an empty library, the backup brings the ordinary folder and entry, and no book or note of one.
    let empty = try Library()
    defer { empty.cleanUp() }
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: empty.context)
    #expect(try empty.folders().map(\.id) == [ordinary.id])
    #expect(try empty.entries().map(\.id) == [entry.id])
    #expect(try empty.context.fetch(FetchDescriptor<Note>()).isEmpty)
    #expect(try empty.context.fetch(FetchDescriptor<BookManifest>()).isEmpty)

    // Restoring it into a library that holds the book changes nothing of the book.
    let book = try #require(try library.folders().first { $0.hasImportedBook })
    let before = (book.name, book.version, try library.entries().filter(\.isInImportedBook).count)
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: library.context)
    #expect(book.name == before.0 && book.version == before.1)
    #expect(try library.entries().filter(\.isInImportedBook).count == before.2)
    #expect(try library.folders().filter(\.hasImportedBook).count == 1)
}

// MARK: - Images and symbol labels

private func importedChapter(_ body: String) async throws -> (Entry, Library) {
    var epub = TestEPUB()
    epub.images = [("pic.png", [1, 2, 3])]
    epub.chapter("a.xhtml", body)
    let library = try Library()
    _ = try await library.importBook(epub)
    return (try #require(try library.entries().first), library)
}

private let imageChapter = """
    <p>Ünï 👋🏽 before<a epub:type="noteref" href="#f1">*</a> and<a epub:type="noteref" href="#f2">†</a> and<a epub:type="noteref" href="#f3">12</a>.</p>
    <img src="pic.png" alt="Map of the town"/>
    <p>After 👋🏽 the picture.</p>
    <img src="pic.png"/>
    <aside epub:type="footnote" id="f1"><p>Star.</p></aside>
    <aside epub:type="footnote" id="f2"><p>Dagger.</p></aside>
    <aside epub:type="footnote" id="f3"><p>Twelve.</p></aside>
    """

@MainActor
@Test func anImageShowsItsAltTextOrANeutralMarkWithoutChangingTheProjection() async throws {
    let (entry, library) = try await importedChapter(imageChapter)
    defer { library.cleanUp() }
    let projection = entry.projection
    let placements = entry.imagePlacements
    #expect(placements.map(\.label) == ["Map of the town", "Image"])

    let map = DisplayMap(placements, textLength: projection.text.utf16.count)
    let shown = map.decorate(NSAttributedString(string: projection.text)).string
    #expect(shown.contains("Map of the town") && shown.contains("Image"))
    // The projection holds none of it, and its hash is the identity import recorded.
    #expect(!projection.text.contains("Map of the town"))
    #expect(projection.identity == entry.textIdentity)
    #expect(entry.renderedTextLength == projection.text.utf16.count)
    // Reading order: the line sits between the paragraphs.
    let order = ["before", "Map of the town", "After", "Image"].compactMap {
        (shown as NSString).range(of: $0).location
    }
    #expect(order == order.sorted())
}

@MainActor
@Test func offsetsBeforeAndAfterAnImageKeepTheirMeaningThroughTheDisplay() async throws {
    let (entry, library) = try await importedChapter(imageChapter)
    defer { library.cleanUp() }
    let projection = entry.projection
    let text = projection.text as NSString
    let map = DisplayMap(entry.imagePlacements, textLength: text.length)
    let shown = map.decorate(NSAttributedString(string: projection.text)).string as NSString

    // Every projection offset survives the round trip.
    for offset in 0...text.length {
        #expect(map.projectionOffset(map.displayOffset(offset)) == offset)
    }
    // A range of text, before and after the image, covers the same characters when displayed.
    for word in ["Ünï 👋🏽", "before", "After 👋🏽 the"] {
        let range = text.range(of: word)
        #expect(range.location != NSNotFound)
        let displayed = map.display(range)
        #expect(shown.substring(with: displayed) == word)
        #expect(map.projection(displayed) == range)
    }
    // A selection that runs across an image line becomes projected text only.
    let across = NSRange(location: 0, length: shown.length)
    #expect(map.projection(across) == NSRange(location: 0, length: text.length))
    // A position inside an image line has no projection offset.
    let line = shown.range(of: "Map of the town")
    #expect(map.projectionOffset(line.location + 2) == nil)
    #expect(map.clampedProjectionOffset(line.location + 2) == map.projection(line).location)
}

@MainActor
@Test func aNoteReferenceIsFoundAtItsLabelWhateverTheLabelHolds() async throws {
    let (entry, library) = try await importedChapter(imageChapter)
    defer { library.cleanUp() }
    let projection = entry.projection
    let refs = projection.inlines.filter { $0.kind == .noteRef }
    #expect(refs.count == 3)
    let expected = ["*", "†", "12"]
    for (ref, label) in zip(refs, expected) {
        let tapped = try #require(TappedNoteReference(at: ref.range.location, in: entry))
        #expect(tapped.reference.label == label)
        #expect((projection.text as NSString).substring(with: ref.range.nsRange) == label)
        // The last character of a longer label counts too; the next one does not.
        let last = TappedNoteReference(at: ref.range.upperBound - 1, in: entry)
        #expect(last?.reference.label == label)
        #expect(TappedNoteReference(at: ref.range.upperBound, in: entry) == nil)
    }
    // Text before the first label is no reference.
    #expect(TappedNoteReference(at: refs[0].range.location - 1, in: entry) == nil)
    #expect(
        NoteReferenceText.resolve(
            try #require(TappedNoteReference(at: refs[1].range.location, in: entry)).reference,
            in: try entry.chapterDocument(), context: library.context) == "Dagger.")
}

// MARK: - Review fixes

@MainActor
@Test func aFailedImportLeavesTheCallersUnsavedChangesAlone() async throws {
    let library = try Library()
    defer { library.cleanUp() }
    let mine = Folder(name: "Mine")
    library.context.insert(mine)
    try library.context.save()
    // The user's change, not saved yet.
    mine.name = "Renamed"
    let extra = Folder(name: "Unsaved")
    library.context.insert(extra)

    var hooks = BookImportHooks()
    hooks.save = { _ in throw Failure() }
    await #expect(throws: Failure.self) { _ = try await library.importBook(hooks: hooks) }
    #expect(mine.name == "Renamed")
    #expect(library.context.hasChanges)
    #expect(try library.folders().map(\.name).sorted() == ["Renamed", "Unsaved"])

    // A good import is visible in the caller's context.
    let outcome = try await library.importBook()
    #expect(try library.folders().contains { $0.id == outcome.folderID })
    #expect(mine.name == "Renamed")
}

@MainActor
@Test func aProjectionIsBuiltAgainOnceAChapterDocumentBecomesReadable() async throws {
    let library = try Library()
    defer { library.cleanUp() }
    _ = try await library.importBook()
    let entry = try #require(try library.entries().first)
    let good = try #require(entry.content?.document)
    let hash = try #require(entry.documentHash)
    let expected = entry.projection.text
    #expect(!expected.isEmpty)

    ProjectionCache.shared.removeAll()
    ChapterDocumentCache.shared.removeAll()
    // No content yet, then bytes that fail the hash: empty, and nothing cached under the hash.
    let content = try #require(entry.content)
    entry.content = nil
    #expect(entry.projection.text.isEmpty)
    entry.content = content
    content.document = Data("{}".utf8)
    #expect(entry.projection.text.isEmpty)
    // The content is repaired: the text is back at once.
    content.document = good
    #expect(entry.documentHash == hash)
    #expect(entry.projection.text == expected)
}

@MainActor
@Test func aFailedSaveOfABookDeletionLeavesItsFilesInPlace() async throws {
    let library = try Library()
    defer { library.cleanUp() }
    let outcome = try await library.importBook()
    let folder = try #require(try library.folders().first)
    let directory = library.storage.directory(of: outcome.folderID)
    let entryCount = try library.entries().count
    let noteCount = try library.context.fetch(FetchDescriptor<Note>()).count

    #expect(throws: Failure.self) {
        try DeletionService.delete(folder, in: library.context, books: library.storage, save: { _ in throw Failure() })
    }
    #expect(FileManager.default.fileExists(atPath: directory.appending(path: "source.epub").path))

    // An ordinary save afterwards finishes nothing: the book, its chapters and notes stay.
    try library.context.save()
    #expect(try library.folders().count == 1)
    #expect(try library.entries().count == entryCount)
    #expect(try library.context.fetch(FetchDescriptor<Note>()).count == noteCount)
    #expect(FileManager.default.fileExists(atPath: directory.appending(path: "source.epub").path))

    // Saved, the files and the records go.
    let again = try #require(try library.folders().first)
    try DeletionService.delete(again, in: library.context, books: library.storage)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
    #expect(try library.folders().isEmpty)
    #expect(try library.entries().isEmpty)
    try library.context.save()
    #expect(try library.folders().isEmpty)
}
