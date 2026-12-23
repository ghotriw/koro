import Foundation
import SwiftData
import Testing
import ZIPFoundation

@testable import Koro

/// A device: an in-memory store and a `Books` directory of its own. Sync keeps its pending state and the books'
/// directory in statics, so these suites run one at a time.
@MainActor
private final class Device {
    let context: ModelContext
    let storage: BookStorage
    private var extra: [URL] = []

    init() throws {
        context = ModelContext(
            try ModelContainer(
                for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
        storage = BookStorage(
            root: FileManager.default.temporaryDirectory.appending(path: "Books-\(UUID().uuidString)"))
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: storage.root)
        extra.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    func track(_ url: URL) -> URL {
        extra.append(url)
        return url
    }

    /// A two-chapter book with an image, no cover (a cover is a shared file outside the book's directory).
    @discardableResult
    func importBook() async throws -> Folder {
        var epub = TestEPUB.standard()
        epub.cover = nil
        let url = try epub.write()
        defer { try? FileManager.default.removeItem(at: url) }
        let outcome = try await BookImportService.importBook(from: url, into: context, storage: storage)
        return try #require(try folders().first { $0.id == outcome.folderID })
    }

    func folders() throws -> [Folder] { try context.fetch(FetchDescriptor<Folder>()) }
    func entries() throws -> [Koro.Entry] { try context.fetch(FetchDescriptor<Koro.Entry>()).inLibraryOrder() }
    func notes() throws -> [Note] { try context.fetch(FetchDescriptor<Note>()) }
    func tombstones() throws -> [Tombstone] { try context.fetch(FetchDescriptor<Tombstone>()) }

    /// The manifest this device sends, as it goes over the wire.
    func manifest() throws -> SyncManifest {
        let wire = try JSONEncoder().encode(try #require(SyncManifest.build(from: context)))
        return try JSONDecoder().decode(SyncManifest.self, from: wire)
    }

    /// This device merges the peer's manifest.
    func merge(_ peer: SyncManifest, from peerID: UUID) throws {
        SyncEngine.bookStorage = storage
        try SyncEngine.merge(published: peer, by: peerID, context: context)
    }

    /// The bytes of a resource this device has, as a file.
    func resource(named name: String) throws -> URL {
        let parts = name.split(separator: ":", maxSplits: 1).map(String.init)
        let data: Data
        switch parts[0] {
        case "bookdata":
            let folder = try #require(try folders().first { $0.id.uuidString == parts[1] })
            data = try #require(try folder.bookDataPayload()).encoded()
        case "bookres":
            let ids = parts[1].split(separator: ":").map(String.init)
            let folderID = try #require(UUID(uuidString: ids[0]))
            return try copy(try #require(storage.file(named: ids[1], of: folderID)))
        case "audio":
            let entry = try #require(try entries().first { $0.id.uuidString == parts[1] })
            guard let url = entry.audioFileURL else { throw Skipped() }
            return try copy(AudioLibrary.file(of: url))
        case "tokens":
            let entry = try #require(try entries().first { $0.id.uuidString == parts[1] })
            data = entry.tokens ?? Data()
        case "body":
            let entry = try #require(try entries().first { $0.id.uuidString == parts[1] })
            data = Data(entry.body.utf8)
        case "doc":
            let entry = try #require(try entries().first { $0.id.uuidString == parts[1] })
            data = try #require(entry.content?.document)
        case "cover":
            let folder = try #require(try folders().first { $0.id.uuidString == parts[1] })
            guard let url = CoverImageManager.shared.getURL(for: folder.coverImageName) else { throw Skipped() }
            return try copy(url)
        default:
            throw Skipped()
        }
        let url = track(URL.temporaryDirectory.appending(path: UUID().uuidString))
        try data.write(to: url)
        return url
    }

    private func copy(_ source: URL) throws -> URL {
        let url = track(URL.temporaryDirectory.appending(path: UUID().uuidString))
        try FileManager.default.copyItem(at: source, to: url)
        return url
    }

    /// This device receives the resources from what the peer has.
    func receive(_ names: [String], from peer: Device, peerID: UUID) throws {
        SyncEngine.bookStorage = storage
        for name in names {
            guard let url = try? peer.resource(named: name) else { continue }
            SyncEngine.handleReceivedResource(
                name: name, at: url, from: peerID, context: context)
        }
    }
}

private struct Skipped: Error {}
private struct Failure: Error {}

/// `receiver` takes what `sender` published: the texts and books first, then missing audio, as `FolderMerge`. Returns the
/// names of the resources it took, or with `deliver` false of those it waits for, and goes on waiting.
@MainActor
@discardableResult
private func sync(from sender: Device, to receiver: Device, peer: UUID = UUID(), deliver: Bool = true) throws
    -> [String]
{
    let manifest = try sender.manifest()
    try receiver.merge(manifest, from: peer)
    guard deliver else {
        try SyncEngine.awaitMissingAudio(in: manifest, from: peer, context: receiver.context)
        return try SyncEngine.needs(from: peer).flatMap { need -> [String] in
            guard need.name.hasPrefix("bookdata:") else { return [need.name] }
            // The receiver learns of a book's resources from its data.
            let id = String(need.name.dropFirst("bookdata:".count))
            let book = try #require(try sender.folders().first { $0.id.uuidString == id })
            let resources = Set(try #require(try book.bookDataPayload()).resources.map(\.hash))
            return [need.name] + resources.sorted().map { "bookres:\(id):\($0)" }
        }
    }
    defer { SyncEngine.discard(from: peer) }
    var asked: Set<String> = []
    var taken: [String] = []
    func fetch() throws {
        while let name = SyncEngine.needs(from: peer).map(\.name).first(where: { !asked.contains($0) }) {
            asked.insert(name)
            if (try? sender.resource(named: name)) != nil {
                taken.append(name)
                try receiver.receive([name], from: sender, peerID: peer)
            } else {
                SyncEngine.resourceUnavailable(name, from: peer, context: receiver.context)
            }
        }
    }
    try fetch()
    try SyncEngine.awaitMissingAudio(in: manifest, from: peer, context: receiver.context)
    try fetch()
    return taken
}

private func isBookData(_ name: String) -> Bool {
    name.hasPrefix("bookdata:") || name.hasPrefix("bookres:") || name.hasPrefix("doc:")
}

// MARK: - Sync

@MainActor
@Suite(.serialized) struct BookSyncTests {
    @Test func aBookArrivesWholeWithItsDocumentsResourcesAndNoSourceFile() async throws {
        let a = try Device()
        let b = try Device()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        let book = try await a.importBook()
        let sent = try sync(from: a, to: b)

        #expect(sent.filter { $0.hasPrefix("doc:") }.count == 2)
        #expect(sent.contains { $0.hasPrefix("bookdata:") })
        #expect(sent.contains { $0.hasPrefix("bookres:") })
        let received = try #require(try b.folders().first)
        #expect(received.id == book.id && received.kind == .book && received.hasImportedBook)
        #expect(received.bookDataHash == book.bookDataHash)
        #expect(try b.entries().map(\.title) == ["One", "Two"])
        for (mine, theirs) in zip(try a.entries(), try b.entries()) {
            #expect(theirs.documentHash == mine.documentHash)
            #expect(theirs.content?.document == mine.content?.document)
            #expect(theirs.sourceRefs == mine.sourceRefs)
            #expect(theirs.documentProblem == nil)
        }
        let manifest = try #require(received.bookManifest)
        #expect(manifest.sourceFileName == nil)
        #expect(try received.bookDataPayload() == (try book.bookDataPayload()))
        // The resources are files named by their hash; the source file stays where it was imported.
        for resource in try #require(try book.bookDataPayload()).resources {
            #expect(b.storage.file(named: resource.hash, of: book.id) != nil)
        }
        #expect(b.storage.file(named: BookImportService.sourceFileName, of: book.id) == nil)
        #expect(a.storage.file(named: BookImportService.sourceFileName, of: book.id) != nil)
        #expect(!FileManager.default.fileExists(atPath: b.storage.staging.path + "/\(book.id.uuidString)"))
    }

    @Test func aBookThatIsNotCompleteLeavesNothingAndAnInterruptedSyncStartsAgain() async throws {
        let a = try Device()
        let b = try Device()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        let book = try await a.importBook()
        let peer = UUID()
        let sent = try sync(from: a, to: b, peer: peer, deliver: false)
        let needed = sent.filter(isBookData)
        #expect(needed.count >= 4)

        // Everything but one document: the folder is not there, no chapter, no file.
        let last = try #require(needed.last { $0.hasPrefix("doc:") })
        try b.receive(needed.filter { $0 != last }, from: a, peerID: peer)
        #expect(try b.folders().isEmpty && b.entries().isEmpty)
        #expect(try b.context.fetch(FetchDescriptor<BookManifest>()).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: b.storage.directory(of: book.id).path))

        // The run ends: what was staged is dropped, and a later arrival of the last one is not taken.
        SyncEngine.discard(from: peer)
        try b.receive([last], from: a, peerID: peer)
        #expect(try b.folders().isEmpty && b.entries().isEmpty)

        // The next sync brings it whole.
        _ = try sync(from: a, to: b, peer: peer)
        #expect(try b.folders().count == 1 && b.entries().count == 2)
    }

    @Test func aDocumentOrResourceThatDoesNotMatchItsHashDropsTheWholeBook() async throws {
        for damaged in ["doc:", "bookres:", "bookdata:"] {
            let a = try Device()
            let b = try Device()
            defer {
                a.cleanUp()
                b.cleanUp()
            }
            let book = try await a.importBook()
            let peer = UUID()
            let sent = try sync(from: a, to: b, peer: peer, deliver: false)
            for name in sent.filter(isBookData) {
                if name.hasPrefix(damaged) {
                    let url = b.track(URL.temporaryDirectory.appending(path: UUID().uuidString))
                    try Data("not what the hash names".utf8).write(to: url)
                    SyncEngine.handleReceivedResource(
                        name: name, at: url, from: peer, context: b.context)
                } else {
                    try b.receive([name], from: a, peerID: peer)
                }
            }
            #expect(try b.folders().isEmpty && b.entries().isEmpty, "damaged \(damaged)")
            #expect(!FileManager.default.fileExists(atPath: b.storage.directory(of: book.id).path))
            // Nothing is left waiting: a good copy later is not applied to a book that was dropped.
            try b.receive(sent.filter(isBookData), from: a, peerID: peer)
            #expect(try b.folders().isEmpty, "damaged \(damaged)")
        }
    }

    @Test func aResourceThatCannotBeHadDropsTheBook() async throws {
        let a = try Device()
        let b = try Device()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        let book = try await a.importBook()
        let peer = UUID()
        let sent = try sync(from: a, to: b, peer: peer, deliver: false)
        let resource = try #require(sent.first { $0.hasPrefix("bookres:") })
        try b.receive(sent.filter { isBookData($0) && $0 != resource }, from: a, peerID: peer)
        SyncEngine.resourceUnavailable(resource, from: peer, context: b.context)
        #expect(try b.folders().isEmpty && b.entries().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: b.storage.directory(of: book.id).path))
    }

    @Test func anUnchangedBookIsNotSentAgainInEitherDirection() async throws {
        let a = try Device()
        let b = try Device()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        try await a.importBook()
        let first = try sync(from: a, to: b)
        #expect(first.contains(where: isBookData))

        let again = try sync(from: a, to: b)
        #expect(!again.contains(where: isBookData))
        let back = try sync(from: b, to: a)
        #expect(!back.contains(where: isBookData))
        #expect(try b.folders().count == 1 && b.entries().count == 2)
        #expect(try a.folders().count == 1 && a.entries().count == 2)
    }

    @Test func aChapterThatChangedHereIsTheOnlyDocumentSentAndTheBookIsNotSentAgain() async throws {
        let a = try Device()
        let b = try Device()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        try await a.importBook()
        _ = try sync(from: a, to: b)

        // A chapter of the receiver is lost: only that chapter's document is asked for again, by hash.
        let lost = try #require(try b.entries().first)
        let others = try b.entries().dropFirst().map(\.id)
        b.context.delete(try #require(lost.content))
        b.context.delete(lost)
        try b.context.save()
        let sent = try sync(from: a, to: b)
        #expect(sent.contains("doc:\(lost.id.uuidString)"))
        for id in others { #expect(!sent.contains("doc:\(id.uuidString)")) }
        #expect(!sent.contains { $0.hasPrefix("bookdata:") || $0.hasPrefix("bookres:") })
        #expect(try b.entries().count == 2)
    }

    @Test func notesAndTheReadingPlaceReachTheOtherDeviceWithTheirTextIdentity() async throws {
        let a = try Device()
        let b = try Device()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        let book = try await a.importBook()
        let chapters = try a.entries()
        let identity = chapters[0].textIdentity
        let note = Note(entryId: chapters[0].id, quote: "One", comment: "title", range: NSRange(location: 0, length: 3))
        note.projectionVersion = identity.version
        note.renderedTextHash = identity.hash
        a.context.insert(note)
        book.setReadingPlace(chapter: chapters[1], offset: 3, now: Date(timeIntervalSince1970: 5_000))
        chapters[0].textOffset = 2
        chapters[0].textOffsetUpdatedAt = Date(timeIntervalSince1970: 4_000)
        chapters[0].textOffsetProjectionVersion = identity.version
        chapters[0].textOffsetTextHash = identity.hash
        try a.context.save()

        _ = try sync(from: a, to: b)
        let received = try #require(try b.folders().first)
        #expect(received.readingPlace == book.readingPlace)
        #expect(received.readingPlace?.entryID == chapters[1].id)
        let receivedNote = try #require(try b.notes().first)
        #expect(receivedNote.id == note.id && receivedNote.entryId == chapters[0].id)
        #expect(receivedNote.range == NSRange(location: 0, length: 3))
        #expect(receivedNote.projectionVersion == identity.version && receivedNote.renderedTextHash == identity.hash)
        let received0 = try #require(try b.entries().first)
        #expect(received0.textOffset == 2)
        #expect(received0.textOffsetTextHash == identity.hash)
    }

    @Test func aPlaceInAChapterWhoseTextIdentityDiffersIsNotTaken() async throws {
        let a = try Device()
        let b = try Device()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        let book = try await a.importBook()
        book.setReadingPlace(chapter: try a.entries()[1], offset: 3, now: Date(timeIntervalSince1970: 5_000))
        book.readingTextHash = "another text"
        try a.context.save()
        _ = try sync(from: a, to: b)
        #expect(try #require(try b.folders().first).readingPlace == nil)
        #expect(try b.entries().count == 2)
    }

    @Test func deletingABookOnAnyDeviceRemovesItsFilesAndTheSourceFileOnTheImportingOne() async throws {
        let a = try Device()
        let b = try Device()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        let book = try await a.importBook()
        _ = try sync(from: a, to: b)
        #expect(a.storage.file(named: BookImportService.sourceFileName, of: book.id) != nil)

        // b deletes the book, and a an ordinary folder with a change not saved yet; the book goes from a at the sync.
        try DeletionService.delete(try #require(try b.folders().first), in: b.context, books: b.storage)
        let ordinary = Folder(name: "Mine")
        let entry = Entry(title: "E", body: "text", folder: ordinary)
        a.context.insert(ordinary)
        a.context.insert(entry)
        try a.context.save()
        entry.title = "Edited, not saved"

        _ = try sync(from: b, to: a)
        #expect(try a.folders().map(\.id) == [ordinary.id])
        #expect(try a.entries().map(\.id) == [entry.id])
        #expect(entry.title == "Edited, not saved")
        #expect(try a.context.fetch(FetchDescriptor<BookManifest>()).isEmpty)
        #expect(try a.context.fetch(FetchDescriptor<EntryContent>()).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: a.storage.directory(of: book.id).path))
        #expect(!FileManager.default.fileExists(atPath: a.storage.stagingDirectory(of: book.id).path))
        // The peer's tombstones came along, so a third device deletes it too.
        let ids = Set(try a.tombstones().map(\.id))
        #expect(ids.contains(book.id))

        // And it does not come back.
        _ = try sync(from: a, to: b)
        _ = try sync(from: b, to: a)
        #expect(try a.folders().map(\.id) == [ordinary.id] && b.folders().map(\.id) == [ordinary.id])
        #expect(try b.context.fetch(FetchDescriptor<BookManifest>()).isEmpty)
    }

    @Test func aBookKeptBecauseItsDeletionCannotBeSavedKeepsItsFilesAndChapters() async throws {
        let a = try Device()
        defer { a.cleanUp() }
        let book = try await a.importBook()
        let other = Entry(title: "Mine", body: "text")
        a.context.insert(other)
        try a.context.save()
        other.title = "Changed before the deletion"

        var saves = 0
        #expect(throws: Failure.self) {
            try DeletionService.delete(
                book, in: a.context, books: a.storage, tombstones: [],
                save: { context in
                    saves += 1
                    if saves > 1 { throw Failure() }
                    try context.save()
                })
        }
        // The failed deletion rolled back itself and nothing else: the other change was saved before it began.
        #expect(other.title == "Changed before the deletion")
        #expect(!a.context.hasChanges)
        #expect(try a.folders().count == 1 && a.entries().filter(\.isInImportedBook).count == 2)
        #expect(a.storage.file(named: BookImportService.sourceFileName, of: book.id) != nil)
        #expect(try a.tombstones().isEmpty)
    }

    /// The failed save is the merge's own: nothing of it may stay pending for a later save to finish.
    @Test func aRestoreThatCannotBeSavedLeavesTheLibraryAsItWas() async throws {
        let a = try Device()
        let b = try Device()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        let book = try await a.importBook()
        let shared = Entry(title: "Newer in the backup", body: "backup text", updatedAt: .now)
        a.context.insert(shared)
        try a.context.save()
        let archive = a.track(try await BackupManager.shared.createBackup(modelContext: a.context, books: a.storage))
        let local = Entry(id: shared.id, title: "Mine", body: "my text", updatedAt: .now.addingTimeInterval(-3600))
        b.context.insert(local)

        var saves = 0
        await #expect(throws: Failure.self) {
            try await BackupManager.shared.restoreBackup(
                from: archive, modelContext: b.context, books: b.storage,
                save: { context in
                    saves += 1
                    if saves > 1 { throw Failure() }
                    try context.save()
                })
        }
        #expect(saves == 2)
        #expect(!b.context.hasChanges)
        try b.context.save()
        #expect(try b.folders().isEmpty)
        #expect(try b.entries().map(\.title) == ["Mine"] && b.entries().map(\.body) == ["my text"])
        #expect(!FileManager.default.fileExists(atPath: b.storage.stagingDirectory(of: book.id).path))

        // The same backup restores whole afterwards.
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: b.context, books: b.storage)
        #expect(try b.folders().map(\.id) == [book.id])
        #expect(try b.entries().count == 3)
    }

    @Test func aChapterOfABookTakesItsTimingsWithTheBookAndItsAudioAfterIt() async throws {
        let fm = FileManager.default
        let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let a = try Device()
        let b = try Device()
        let audio = documents.appending(path: "\(UUID().uuidString).m4a")
        let bytes = Data("some audio".utf8)
        try bytes.write(to: audio)
        defer {
            a.cleanUp()
            b.cleanUp()
            try? fm.removeItem(at: audio)
        }
        try await a.importBook()
        let chapter = try #require(try a.entries().first)
        let timings = try chapter.evenTimings()
        try AudioLibrary.install(
            audio, as: audio, in: chapter, tokens: timings, timingsIdentity: chapter.textIdentity,
            hash: FileHashing.sha256(data: bytes), update: { _ in })
        try a.context.save()

        let peer = UUID()
        let needed = try sync(from: a, to: b, peer: peer, deliver: false)
        #expect(needed.contains("tokens:\(chapter.id.uuidString)") && !needed.contains { $0.hasPrefix("audio:") })
        // The timings come before the book is complete: they wait, and the book is not in yet.
        try b.receive(needed.filter { $0.hasPrefix("tokens:") }, from: a, peerID: peer)
        #expect(try b.folders().isEmpty && b.entries().isEmpty)
        try b.receive(needed.filter(isBookData), from: a, peerID: peer)
        #expect(try b.entries().first { $0.id == chapter.id }?.localAudioState == .missing)
        try SyncEngine.awaitMissingAudio(in: try a.manifest(), from: peer, context: b.context)
        try b.receive(["audio:\(chapter.id.uuidString)"], from: a, peerID: peer)

        let received = try #require(try b.entries().first { $0.id == chapter.id })
        defer { received.audioFileURL.map { try? fm.removeItem(at: AudioLibrary.file(of: $0)) } }
        #expect(received.audioHash == chapter.audioHash && received.tokens == timings)
        #expect(try Data(contentsOf: AudioLibrary.file(of: #require(received.audioFileURL))) == bytes)
        #expect(received.version == chapter.version)
        // The other chapter has none and is applied with the book.
        #expect(try b.entries().count == 2)
    }

    @Test func aChapterWhoseTimingsDoNotComeKeepsAnOlderVersionSoTheNextSyncAsksAgain() async throws {
        let fm = FileManager.default
        let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let a = try Device()
        let b = try Device()
        let audio = documents.appending(path: "\(UUID().uuidString).m4a")
        try Data("some audio".utf8).write(to: audio)
        defer {
            a.cleanUp()
            b.cleanUp()
            try? fm.removeItem(at: audio)
        }
        try await a.importBook()
        let chapter = try #require(try a.entries().first)
        try AudioLibrary.installTimed(
            audio, as: audio, in: chapter, hash: FileHashing.sha256(data: Data("some audio".utf8)),
            update: { _ in })
        chapter.version = 3
        try a.context.save()

        let peer = UUID()
        let sent = try sync(from: a, to: b, peer: peer, deliver: false)
        try b.receive(sent.filter(isBookData), from: a, peerID: peer)
        SyncEngine.resourceUnavailable("tokens:\(chapter.id.uuidString)", from: peer, context: b.context)

        // The book is whole and readable; the chapter without its audio is older than the peer's.
        #expect(try b.entries().count == 2)
        let received = try #require(try b.entries().first { $0.id == chapter.id })
        #expect(received.audioHash == nil && received.version < chapter.version)
        let again = try sync(from: a, to: b)
        #expect(Set(again) == ["tokens:\(chapter.id.uuidString)", "audio:\(chapter.id.uuidString)"])
        let completed = try #require(try b.entries().first { $0.id == chapter.id })
        defer { completed.audioFileURL.map { try? fm.removeItem(at: AudioLibrary.file(of: $0)) } }
        #expect(completed.localAudioState == .available)
        #expect(completed.audioHash == chapter.audioHash && completed.version == 3)
    }

    @Test func aChapterDocumentOfAnotherHashIsKeptLocalAndNothingIsTaken() async throws {
        let a = try Device()
        let b = try Device()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        try await a.importBook()
        _ = try sync(from: a, to: b)
        let mine = try #require(try a.entries().first)
        let theirs = try #require(try b.entries().first { $0.id == mine.id })
        let kept = (theirs.content?.document, theirs.documentHash, theirs.renderedTextHash)

        let changed = Data("changed".utf8)
        mine.content?.document = changed
        mine.documentHash = FileHashing.sha256(data: changed)
        mine.renderedTextHash = "other text"
        mine.title = "Renamed"
        mine.markAsUpdated()
        try a.context.save()
        _ = try sync(from: a, to: b)
        #expect(theirs.content?.document == kept.0 && theirs.documentHash == kept.1)
        #expect(theirs.renderedTextHash == kept.2)

        // A backup of the other document changes nothing of it either.
        let archive = try await BackupManager.shared.createBackup(modelContext: a.context, books: a.storage)
        defer { try? FileManager.default.removeItem(at: archive) }
        theirs.updatedAt = Date(timeIntervalSince1970: 1)
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: b.context, books: b.storage)
        #expect(theirs.content?.document == kept.0 && theirs.documentHash == kept.1)
        #expect(theirs.renderedTextHash == kept.2)
    }

    @Test func aBookWhoseContentsNameAChapterThePeerDidNotListIsDroppedWhole() async throws {
        let a = try Device()
        let b = try Device()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        let book = try await a.importBook()
        let peer = UUID()
        // The test book has no contents of its own: name both chapters in them.
        let items = try a.entries().map { BookContentsItem(label: $0.title, entryID: $0.id, anchor: nil) }
        try #require(book.bookManifest).contents = try JSONEncoder().encode(items)
        book.bookDataHash = try #require(try book.bookDataPayload()).hash
        try a.context.save()
        var manifest = try a.manifest()
        let missing = try #require(try a.entries().last)
        manifest.entries.removeAll { $0.id == missing.id }
        try b.merge(manifest, from: peer)
        try b.receive(SyncEngine.needs(from: peer).map(\.name), from: a, peerID: peer)
        #expect(try b.folders().isEmpty && b.entries().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: b.storage.directory(of: book.id).path))
    }

    @Test func aMarkdownEntryInABookKindFolderStillSyncsAsBefore() async throws {
        let a = try Device()
        let b = try Device()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        let folder = Folder(name: "Reading list")
        folder.kind = .book
        let entry = Entry(title: "E", body: "text", folder: folder)
        a.context.insert(folder)
        a.context.insert(entry)
        entry.recordBodyIdentity()
        try a.context.save()
        let sent = try sync(from: a, to: b)
        #expect(sent.contains("body:\(entry.id.uuidString)"))
        #expect(try b.entries().map(\.body) == ["text"])
        #expect(try #require(try b.folders().first).bookManifest == nil)
    }
}

// MARK: - Backup

@MainActor
@Suite(.serialized) struct BookBackupTests {
    /// A library with a book that has notes, positions, a reading place and its source file.
    private func library() async throws -> (Device, Folder, [Koro.Entry], Note) {
        let a = try Device()
        let book = try await a.importBook()
        let chapters = try a.entries()
        let identity = chapters[0].textIdentity
        let note = Note(entryId: chapters[0].id, quote: "One", comment: "title", range: NSRange(location: 0, length: 3))
        note.projectionVersion = identity.version
        note.renderedTextHash = identity.hash
        a.context.insert(note)
        book.setReadingPlace(chapter: chapters[1], offset: 3, now: Date(timeIntervalSince1970: 5_000))
        chapters[0].textOffset = 2
        chapters[0].textOffsetUpdatedAt = Date(timeIntervalSince1970: 4_000)
        chapters[0].textOffsetProjectionVersion = identity.version
        chapters[0].textOffsetTextHash = identity.hash
        try a.context.save()
        return (a, book, chapters, note)
    }

    private func backup(of device: Device) async throws -> URL {
        let archive = try await BackupManager.shared.createBackup(modelContext: device.context, books: device.storage)
        return device.track(archive)
    }

    @Test func aBookRoundTripsIntoAnEmptyStoreWithItsPlaceNotesAndSource() async throws {
        let (a, book, chapters, note) = try await library()
        let empty = try Device()
        defer {
            a.cleanUp()
            empty.cleanUp()
        }
        let archive = try await backup(of: a)
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: empty.context, books: empty.storage)

        let restored = try #require(try empty.folders().first)
        #expect(restored.id == book.id && restored.kind == .book && restored.hasImportedBook)
        #expect(restored.bookDataHash == book.bookDataHash)
        #expect(try restored.bookDataPayload() == (try book.bookDataPayload()))
        #expect(restored.readingPlace == book.readingPlace)
        let entries = try empty.entries()
        #expect(entries.map(\.id) == chapters.map(\.id))
        for (mine, theirs) in zip(chapters, entries) {
            #expect(theirs.contentKind == .document)
            #expect(theirs.content?.document == mine.content?.document)
            #expect(theirs.documentHash == mine.documentHash && theirs.textIdentity == mine.textIdentity)
            #expect(theirs.sourceRefs == mine.sourceRefs)
            #expect(theirs.documentProblem == nil)
        }
        #expect(entries[0].textOffset == 2 && entries[0].textOffsetTextHash == chapters[0].textIdentity.hash)
        let restoredNote = try #require(try empty.notes().first)
        #expect(restoredNote.id == note.id && restoredNote.range == note.range)
        #expect(restoredNote.projectionVersion == note.projectionVersion)
        for resource in try #require(try book.bookDataPayload()).resources {
            #expect(
                try Data(contentsOf: #require(empty.storage.file(named: resource.hash, of: book.id)))
                    == Data(contentsOf: #require(a.storage.file(named: resource.hash, of: book.id))))
        }
        // The device that made the backup had the source file, so the restore brings it.
        let source = try #require(empty.storage.file(named: BookImportService.sourceFileName, of: book.id))
        #expect(
            try Data(contentsOf: source)
                == Data(contentsOf: #require(a.storage.file(named: "source.epub", of: book.id))))
        #expect(restored.bookManifest?.sourceFileName == BookImportService.sourceFileName)
        #expect(!FileManager.default.fileExists(atPath: empty.storage.stagingDirectory(of: book.id).path))
    }

    @Test func aRestoreNeverRemovesOrReplacesALocalSourceFileAndAbackupWithoutOneKeepsIt() async throws {
        let (a, book, _, _) = try await library()
        defer { a.cleanUp() }
        // A backup made where the source file is absent.
        let receiver = try Device()
        defer { receiver.cleanUp() }
        _ = try sync(from: a, to: receiver)
        #expect(receiver.storage.file(named: BookImportService.sourceFileName, of: book.id) == nil)
        let without = try await backup(of: receiver)
        let with = try await backup(of: a)

        // Into the importing device, which has the source: the backup without it removes nothing.
        let local = try #require(a.storage.file(named: BookImportService.sourceFileName, of: book.id))
        try Data("the local copy".utf8).write(to: local)
        try await BackupManager.shared.restoreBackup(from: without, modelContext: a.context, books: a.storage)
        #expect(try Data(contentsOf: local) == Data("the local copy".utf8))
        // And one with it restores it only where there is none.
        try await BackupManager.shared.restoreBackup(from: with, modelContext: a.context, books: a.storage)
        #expect(try Data(contentsOf: local) == Data("the local copy".utf8))

        // Into a device without one, a backup that has it brings it, and one without it brings none.
        let third = try Device()
        defer { third.cleanUp() }
        try await BackupManager.shared.restoreBackup(from: without, modelContext: third.context, books: third.storage)
        #expect(third.storage.file(named: BookImportService.sourceFileName, of: book.id) == nil)
        #expect(try #require(try third.folders().first).bookManifest?.sourceFileName == nil)
        try await BackupManager.shared.restoreBackup(from: with, modelContext: third.context, books: third.storage)
        #expect(third.storage.file(named: BookImportService.sourceFileName, of: book.id) != nil)
        #expect(try #require(try third.folders().first).bookManifest?.sourceFileName == "source.epub")
    }

    /// The app was killed between the save of a restore and the move of the files it staged.
    @Test func launchFinishesARestoreThatGaveABookTheFilesItLacked() async throws {
        let (a, book, _, _) = try await library()
        let b = try Device()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        _ = try sync(from: a, to: b)
        let name = BookImportService.sourceFileName
        let resource = try #require(try book.bookDataPayload()?.resources.first?.hash)
        let resourceFile = b.storage.directory(of: book.id).appending(path: resource)
        try FileManager.default.removeItem(at: resourceFile)
        let source = try #require(a.storage.file(named: name, of: book.id))
        try b.storage.stage(
            [name: source, resource: #require(a.storage.file(named: resource, of: book.id)), "stray": source],
            of: book.id)
        try #require(try b.folders().first?.bookManifest).sourceFileName = name
        try b.context.save()

        struct Failure: Error {}
        let failed = try b.storage.resolveStaging(in: b.context, move: { _, _ in throw Failure() })
        #expect(failed.failed == [book.id])
        #expect(b.storage.file(named: name, of: book.id) != nil)

        #expect(try b.storage.resolveStaging(in: b.context).completed == [book.id])
        let directory = b.storage.directory(of: book.id)
        #expect(try Data(contentsOf: directory.appending(path: name)) == Data(contentsOf: source))
        #expect(FileManager.default.fileExists(atPath: resourceFile.path))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "stray").path))
        #expect(!FileManager.default.fileExists(atPath: b.storage.stagingDirectory(of: book.id).path))
    }

    /// A staged file that cannot be read may be the only copy: it waits for the next launch.
    @Test func launchKeepsAStagedFileItCannotRead() async throws {
        let (a, book, _, _) = try await library()
        defer { a.cleanUp() }
        let fm = FileManager.default
        let resource = try #require(try book.bookDataPayload()?.resources.first?.hash)
        let file = a.storage.directory(of: book.id).appending(path: resource)
        let staging = a.storage.stagingDirectory(of: book.id)
        let staged = staging.appending(path: resource)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        try fm.moveItem(at: file, to: staged)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: staged.path)
        #expect(try a.storage.resolveStaging(in: a.context).failed == [book.id])
        #expect(fm.fileExists(atPath: staged.path))

        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: staged.path)
        #expect(try a.storage.resolveStaging(in: a.context).completed == [book.id])
        #expect(fm.fileExists(atPath: file.path) && !fm.fileExists(atPath: staging.path))
    }

    /// A file cut short while it was copied is not taken for the book's own.
    @Test func launchDropsAStagedFileThatWasNotCopiedWhole() async throws {
        let (a, book, _, _) = try await library()
        defer { a.cleanUp() }
        let resource = try #require(try book.bookDataPayload()?.resources.first?.hash)
        let file = a.storage.directory(of: book.id).appending(path: resource)
        try FileManager.default.removeItem(at: file)
        let staging = a.storage.stagingDirectory(of: book.id)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data([1]).write(to: staging.appending(path: resource))
        try a.storage.resolveStaging(in: a.context)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(!FileManager.default.fileExists(atPath: staging.path))
    }

    /// Unpacks the archive, changes it, and packs it again.
    private func tampered(_ archive: URL, in device: Device, _ change: (URL) throws -> Void) throws -> URL {
        let fm = FileManager.default
        let directory = device.track(URL.temporaryDirectory.appending(path: UUID().uuidString))
        try fm.unzipItem(at: archive, to: directory)
        var root = directory
        let items = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        if items.count == 1, items[0].hasDirectoryPath { root = items[0] }
        try change(root)
        let result = device.track(URL.temporaryDirectory.appending(path: "\(UUID().uuidString).korobackup"))
        try fm.zipItem(at: root, to: result, shouldKeepParent: false)
        return result
    }

    @Test func aRestoreRefusesABookWhoseDocumentResourceOrDataDoesNotMatchItsHash() async throws {
        let (a, book, _, _) = try await library()
        let empty = try Device()
        defer {
            a.cleanUp()
            empty.cleanUp()
        }
        let archive = try await backup(of: a)
        let fm = FileManager.default
        let damages: [(String, (URL) throws -> Void)] = [
            (
                "document",
                { root in
                    let file = try #require(
                        try fm.contentsOfDirectory(
                            at: root.appending(path: "documents"), includingPropertiesForKeys: nil
                        )
                        .first)
                    try Data("{}".utf8).write(to: file)
                }
            ),
            (
                "resource",
                { root in
                    let folder = root.appending(path: "books/\(book.id.uuidString)/resources")
                    let file = try #require(
                        try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
                    try Data("changed".utf8).write(to: file)
                }
            ),
            (
                "missing resource",
                { root in
                    let folder = root.appending(path: "books/\(book.id.uuidString)/resources")
                    try fm.removeItem(
                        at: try #require(try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first))
                }
            ),
            (
                "book data",
                { root in
                    try Data("{}".utf8).write(to: root.appending(path: "books/\(book.id.uuidString)/data.json"))
                }
            ),
            (
                "missing document",
                { root in
                    let file = try #require(
                        try fm.contentsOfDirectory(
                            at: root.appending(path: "documents"), includingPropertiesForKeys: nil
                        )
                        .first)
                    try fm.removeItem(at: file)
                }
            ),
        ]
        for (name, change) in damages {
            let damaged = try tampered(archive, in: empty, change)
            await #expect(throws: (any Error).self, "\(name)") {
                try await BackupManager.shared.restoreBackup(
                    from: damaged, modelContext: empty.context, books: empty.storage)
            }
            // Nothing changed: no folder, chapter, note or file.
            #expect(try empty.folders().isEmpty && empty.entries().isEmpty && empty.notes().isEmpty, "\(name)")
            #expect(!empty.context.hasChanges, "\(name)")
            #expect(!FileManager.default.fileExists(atPath: empty.storage.root.path), "\(name)")
        }
        // The archive itself restores.
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: empty.context, books: empty.storage)
        #expect(try empty.folders().count == 1 && empty.entries().count == 2)
    }

    @Test func aRestoreOverTheSameBookKeepsItsDocumentsAndMergesPositionsAndNotes() async throws {
        let (a, book, chapters, note) = try await library()
        defer { a.cleanUp() }
        let archive = try await backup(of: a)

        // Here: a newer place and a note the backup lacks.
        book.setReadingPlace(chapter: chapters[0], offset: 1, now: Date(timeIntervalSince1970: 9_000))
        let extra = Note(entryId: chapters[1].id, quote: "Second", range: NSRange(location: 0, length: 6))
        a.context.insert(extra)
        try a.context.save()
        let document = chapters[0].content
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: a.context, books: a.storage)

        #expect(chapters[0].content === document)
        #expect(book.readingPlace?.entryID == chapters[0].id && book.readingPlace?.offset == 1)
        #expect(Set(try a.notes().map(\.id)) == [note.id, extra.id])
        #expect(try a.folders().count == 1 && a.entries().count == 2)
    }
}

// MARK: - Fetching missing audio

/// Decision 19 of docs/books-speech.md: whether a device fetches the file of audio both records name does not
/// depend on which record is newer. The device that wants it says so in its manifest; the other sends it.
@MainActor
@Suite(.serialized) struct AudioFetchSyncTests {
    private let bytes = Data((0..<2_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })

    /// Two devices that hold the same book, the first chapter of which has generated audio on both.
    private func pair() async throws -> (a: Device, b: Device, hash: String) {
        let a = try Device()
        let b = try Device()
        try await a.importBook()
        _ = try sync(from: a, to: b)
        let hash = FileHashing.sha256(data: bytes)
        let chapter = try #require(try a.entries().first)
        let file = a.track(
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appending(path: "\(UUID().uuidString).m4a"))
        try bytes.write(to: file)
        try AudioLibrary.installTimed(
            file, as: file, in: chapter, hash: hash,
            update: {
                $0.audioOrigin = SpeechInput.origin(
                    textIdentity: $0.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
                $0.markAsUpdated()
            }, commit: { try a.context.save() })
        _ = try sync(from: a, to: b)
        let received = try #require(try b.entries().first)
        #expect(received.audioHash == hash && received.localAudioState == .available)
        return (a, b, hash)
    }

    /// The chapter on `b` loses its file without losing its record, as after a restore or a lost file.
    private func loseFile(on device: Device, state: LocalAudioState = .missing) throws -> Koro.Entry {
        let chapter = try #require(try device.entries().first)
        if let url = chapter.audioFileURL { try? FileManager.default.removeItem(at: AudioLibrary.file(of: url)) }
        chapter.audioFileURL = nil
        chapter.localAudioState = state
        try device.context.save()
        return chapter
    }

    private func audioNames(_ sent: [String]) -> [String] { sent.filter { $0.hasPrefix("audio:") } }

    @Test func equalRecordsEqualHashesNoLocalFileTheFileIsFetched() async throws {
        let (a, b, hash) = try await pair()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        let chapter = try loseFile(on: b)
        let version = chapter.version
        let sent = try sync(from: a, to: b)

        #expect(audioNames(sent).count == 1)
        #expect(chapter.localAudioState == .available)
        #expect(chapter.audioFileURL != nil)
        #expect(try Data(contentsOf: AudioLibrary.file(of: try #require(chapter.audioFileURL))) == bytes)
        #expect(chapter.audioHash == hash)
        #expect(chapter.version == version)  // the record is untouched
    }

    @Test func aNewerLocalRecordStillFetchesTheFile() async throws {
        let (a, b, hash) = try await pair()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        let chapter = try loseFile(on: b)
        chapter.markAsUpdated()  // this device's record is the newer one
        try b.context.save()
        let sent = try sync(from: a, to: b)

        #expect(audioNames(sent).count == 1)
        #expect(chapter.localAudioState == .available)
        #expect(chapter.audioHash == hash)
    }

    @Test func aNewerPeerRecordWithTheSameAudioAlsoFetchesTheFile() async throws {
        let (a, b, _) = try await pair()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        let chapter = try loseFile(on: b)
        try #require(try a.entries().first).markAsUpdated()
        try a.context.save()
        let sent = try sync(from: a, to: b)
        #expect(audioNames(sent).count == 1)
        #expect(chapter.localAudioState == .available)
    }

    /// The peer's newer record renames the chapter and names the same audio, whose file the peer has freed and
    /// this device lacks: the rename is applied, and the audio stays missing. An update never waits for a file.
    @Test func aNewerRecordIsAppliedWhileTheAudioStaysMissingWhenThePeerHasFreedItToo() async throws {
        let (a, b, hash) = try await pair()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        let chapter = try loseFile(on: b)
        let source = try loseFile(on: a, state: .evicted)
        source.title = "Renamed on the peer"
        source.markAsUpdated()
        try a.context.save()

        let sent = try sync(from: a, to: b)
        #expect(audioNames(sent).isEmpty)
        #expect(chapter.title == "Renamed on the peer")
        #expect(chapter.version == source.version)
        #expect(chapter.audioHash == hash)
        #expect(chapter.localAudioState == .missing)
        #expect(chapter.audioFileURL == nil)
        SyncEngine.discardAllPending()
    }

    /// The same update, from a peer that has the file: the update applies at once and the file arrives in the same
    /// sync through the request for the missing file.
    @Test func aNewerRecordWithTheFileOnThePeerAppliesAndTheFileComesToo() async throws {
        let (a, b, hash) = try await pair()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        let chapter = try loseFile(on: b)
        let source = try #require(try a.entries().first)
        source.title = "Renamed on the peer"
        source.markAsUpdated()
        try a.context.save()

        let sent = try sync(from: a, to: b)
        #expect(audioNames(sent).count == 1)
        #expect(chapter.title == "Renamed on the peer")
        #expect(chapter.audioHash == hash)
        #expect(chapter.localAudioState == .available)
    }

    @Test func freedAudioIsNotFetchedUntilTheUserAsks() async throws {
        let (a, b, _) = try await pair()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        let chapter = try loseFile(on: b, state: .evicted)
        #expect(audioNames(try sync(from: a, to: b)).isEmpty)
        #expect(chapter.localAudioState == .evicted)
        #expect(chapter.audioFileURL == nil)

        AudioLibrary.requestFetch(of: chapter)
        #expect(audioNames(try sync(from: a, to: b)).count == 1)
        #expect(chapter.localAudioState == .available)
    }

    @Test func freedAudioStaysFreedWhenThePeersAudioChanges() async throws {
        let (a, b, hash) = try await pair()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        let chapter = try loseFile(on: b, state: .evicted)
        // The peer regenerates the chapter: another hash, a newer record.
        let regenerated = Data("regenerated audio".utf8)
        let source = try #require(try a.entries().first)
        let file = a.track(
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appending(path: "\(UUID().uuidString).m4a"))
        try regenerated.write(to: file)
        try AudioLibrary.installTimed(
            file, as: file, in: source, hash: FileHashing.sha256(data: regenerated),
            update: { $0.markAsUpdated() }, commit: { try a.context.save() })

        _ = try sync(from: a, to: b)
        #expect(chapter.audioHash == FileHashing.sha256(data: regenerated))
        #expect(chapter.audioHash != hash)
        #expect(chapter.localAudioState == .evicted)
        #expect(chapter.audioFileURL == nil)
    }

    @Test func aFileThatIsNotTheAudioWantedIsDiscarded() async throws {
        let (a, b, _) = try await pair()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        let chapter = try loseFile(on: b)
        let sent = try sync(from: a, to: b, deliver: false)
        #expect(audioNames(sent).count == 1)
        // Something else arrives under the wanted name.
        let wrong = b.track(URL.temporaryDirectory.appending(path: UUID().uuidString))
        try Data("not it".utf8).write(to: wrong)
        SyncEngine.handleReceivedResource(
            name: "audio:\(chapter.id.uuidString)", at: wrong, from: UUID(), context: b.context)
        #expect(chapter.localAudioState == .missing)
        #expect(chapter.audioFileURL == nil)
        SyncEngine.discardAllPending()
    }

    @Test func audioNobodyAskedForIsNotTaken() async throws {
        let (a, b, _) = try await pair()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        let chapter = try loseFile(on: b, state: .evicted)
        let stray = b.track(URL.temporaryDirectory.appending(path: UUID().uuidString))
        try bytes.write(to: stray)
        SyncEngine.handleReceivedResource(
            name: "audio:\(chapter.id.uuidString)", at: stray, from: UUID(), context: b.context)
        #expect(chapter.localAudioState == .evicted)
        #expect(chapter.audioFileURL == nil)
    }

    @Test func whenNeitherSideHasTheFileTheChapterStaysMissing() async throws {
        let (a, b, hash) = try await pair()
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        _ = try loseFile(on: a)
        let chapter = try loseFile(on: b)
        #expect(audioNames(try sync(from: a, to: b)).isEmpty)
        #expect(chapter.localAudioState == .missing && chapter.audioHash == hash)
        #expect(chapter.audioFileURL == nil)
    }
}

// MARK: - Convergence

/// Three devices that change the same library apart, then sync in every order. Each reads whole manifests of the
/// others, as from a sync folder.
@MainActor
@Suite(.serialized) struct SyncConvergenceTests {
    private static let orders = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]

    private struct Library {
        let folder = UUID(), one = UUID(), two = UUID(), note = UUID()
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000)
    }

    /// A folder with two entries, one with a note, the same on every device.
    private func fill(_ device: Device, _ ids: Library) throws {
        let folder = Folder(id: ids.folder, name: "Folder", createdAt: ids.date, updatedAt: ids.date)
        device.context.insert(folder)
        for (index, id) in [ids.one, ids.two].enumerated() {
            let entry = Entry(
                id: id, title: "Entry \(index)", body: "alpha beta gamma", createdAt: ids.date, updatedAt: ids.date,
                sortOrder: index)
            entry.recordBodyIdentity()
            entry.bodyHash = FileHashing.sha256(string: entry.body)
            entry.folder = folder
            device.context.insert(entry)
        }
        let note = Note(
            id: ids.note, entryId: ids.one, quote: "beta", comment: "", range: NSRange(location: 6, length: 4),
            createdAt: ids.date, updatedAt: ids.date)
        device.context.insert(note)
        try device.context.save()
    }

    /// What must be the same everywhere.
    private func state(of device: Device) throws -> [String] {
        try device.folders().map { "folder \($0.id) \($0.name) v\($0.version)" }.sorted()
            + device.entries().map {
                "entry \($0.id) \($0.title) \($0.body) in \($0.folder?.name ?? "-") v\($0.version)"
            }.sorted()
            + device.notes().map { "note \($0.id) \($0.quote) \($0.comment) at \($0.rangeLocation) v\($0.version)" }
            .sorted()
            + device.tombstones().map { "tombstone \($0.id) v\($0.version)" }.sorted()
    }

    /// Runs `change` on three devices, syncs them in `order` until nothing should change, and returns the one state.
    private func converge(
        _ order: [Int], _ ids: Library, _ change: ([Device]) throws -> Void
    ) throws -> [String] {
        let devices = try (0..<3).map { _ in try Device() }
        defer {
            SyncEngine.discardAll()
            for device in devices { device.cleanUp() }
        }
        for device in devices { try fill(device, ids) }
        try change(devices)
        for device in devices { try device.context.save() }
        var states: [[String]] = []
        for _ in 0..<3 {
            for reader in order {
                for writer in order where writer != reader {
                    let peer = UUID()
                    let manifest = try devices[writer].manifest()
                    try devices[reader].merge(manifest, from: peer)
                    // Whatever the reader does not wait for is discarded.
                    let names = manifest.entries.flatMap { ["body:\($0.id.uuidString)", "tokens:\($0.id.uuidString)"] }
                    try devices[reader].receive(names, from: devices[writer], peerID: peer)
                    try devices[reader].context.save()
                }
            }
            states = try devices.map(state)
        }
        #expect(states[0] == states[1] && states[1] == states[2], "order \(order): \(states)")
        return states[0]
    }

    /// The state after `change`, which must not depend on the order.
    private func outcome(_ ids: Library, _ change: ([Device]) throws -> Void) throws -> [String] {
        let states = try Self.orders.map { try converge($0, ids, change) }
        #expect(Set(states).count == 1, "\(states)")
        return states[0]
    }

    private func entry(_ id: UUID, on device: Device) throws -> Koro.Entry {
        try #require(try device.entries().first { $0.id == id })
    }

    @Test func aDeletionWinsOverAnEditOfTheSameVersion() throws {
        let ids = Library()
        let state = try outcome(ids) { devices in
            let edited = try entry(ids.one, on: devices[0])
            edited.title = "Edited"
            edited.markAsUpdated()
            try DeletionService.delete(try entry(ids.one, on: devices[1]), in: devices[1].context)
        }
        #expect(!state.contains { $0.hasPrefix("entry \(ids.one)") || $0.hasPrefix("note") })
        #expect(state.contains { $0.hasPrefix("tombstone \(ids.one)") })
        #expect(state.contains { $0.hasPrefix("entry \(ids.two)") })
    }

    @Test func anEditOfAHigherVersionBringsADeletedEntryBack() throws {
        let ids = Library()
        let state = try outcome(ids) { devices in
            let edited = try entry(ids.one, on: devices[0])
            for title in ["Edited", "Edited twice"] {
                edited.title = title
                edited.markAsUpdated()
            }
            try DeletionService.delete(try entry(ids.one, on: devices[1]), in: devices[1].context)
        }
        #expect(state.contains { $0.contains("\(ids.one) Edited twice alpha beta gamma in Folder") })
        #expect(!state.contains { $0.hasPrefix("tombstone \(ids.one)") })
    }

    @Test func threeEditsOfOneVersionEndInOne() throws {
        let ids = Library()
        let state = try outcome(ids) { devices in
            for (index, device) in devices.enumerated() {
                let entry = try entry(ids.one, on: device)
                entry.title = "Title \(index)"
                entry.replaceBody("body \(index)")
                entry.bodyHash = FileHashing.sha256(string: entry.body)
                NoteAnchoring.reanchorNotes(of: entry, in: device.context)
                let folder = try #require(try device.folders().first)
                folder.name = "Name \(index)"
                let note = try #require(try device.notes().first)
                note.comment = "Comment \(index)"
                // The same moment on all three: only the contents tell them apart.
                (entry.version, entry.updatedAt) = (5, ids.date)
                (folder.version, folder.updatedAt) = (5, ids.date)
                (note.version, note.updatedAt) = (5, ids.date)
            }
        }
        #expect(state.contains { $0.contains("Title 2 body 2 in Name 2") })
        #expect(state.contains { $0.contains("Comment 2") })
    }

    @Test func aCommentIsNotLostToTheNoteMovingWithNewText() throws {
        let ids = Library()
        let state = try outcome(ids) { devices in
            let entry = try entry(ids.one, on: devices[0])
            entry.replaceBody("new words, then alpha beta gamma")
            entry.bodyHash = FileHashing.sha256(string: entry.body)
            entry.markAsUpdated()
            NoteAnchoring.reanchorNotes(of: entry, in: devices[0].context)
            let note = try #require(try devices[1].notes().first)
            note.comment = "Written elsewhere"
            note.markAsUpdated()
        }
        #expect(state.contains { $0.contains("beta Written elsewhere at 22 v1") })
    }

    @Test func whatIsInADeletedFolderGoesWithItAlsoWhenOthersChangedIt() throws {
        let ids = Library()
        let added = UUID()
        let state = try outcome(ids) { devices in
            try DeletionService.delete(try #require(try devices[0].folders().first), in: devices[0].context)
            let edited = try entry(ids.one, on: devices[1])
            for _ in 0..<3 { edited.markAsUpdated() }
            let new = Entry(id: added, title: "New", body: "new", createdAt: ids.date, updatedAt: ids.date)
            new.recordBodyIdentity()
            new.bodyHash = FileHashing.sha256(string: new.body)
            new.folder = try devices[1].folders().first
            devices[1].context.insert(new)
        }
        #expect(!state.contains { !$0.hasPrefix("tombstone") })
        #expect(state.contains { $0.hasPrefix("tombstone \(added)") })
    }

    @Test func aDeletedNoteAndADeletedFolderStayDeleted() throws {
        let ids = Library()
        let state = try outcome(ids) { devices in
            let note = try #require(try devices[0].notes().first)
            note.comment = "Kept?"
            note.markAsUpdated()
            try DeletionService.delete(try #require(try devices[1].notes().first), in: devices[1].context)
            let folder = try #require(try devices[2].folders().first)
            try DeletionService.delete(folder, in: devices[2].context)
        }
        #expect(!state.contains { !$0.hasPrefix("tombstone") })
    }

    @Test func aFailedReadOfTheLibraryChangesNothing() throws {
        let ids = Library()
        let (device, peer) = (try Device(), try Device())
        defer {
            device.cleanUp()
            peer.cleanUp()
        }
        try fill(device, ids)
        try fill(peer, ids)
        try DeletionService.delete(try entry(ids.one, on: peer), in: peer.context)
        try peer.context.save()
        let before = try state(of: device)
        #expect(throws: Failure.self) {
            try SyncEngine.$willRead.withValue({ throw Failure() }) {
                try device.merge(peer.manifest(), from: UUID())
            }
        }
        #expect(try state(of: device) == before)
        try device.merge(peer.manifest(), from: UUID())
        #expect(try device.entries().map(\.id) == [ids.two])
    }

    @Test func aFailedMergeWithOnePeerLeavesTheTransferOfAnother() throws {
        let ids = Library()
        let (device, first, second) = (try Device(), try Device(), try Device())
        defer {
            SyncEngine.discardAll()
            for device in [device, first, second] { device.cleanUp() }
        }
        try fill(first, ids)
        try fill(second, Library())
        let peer = UUID()
        try device.merge(first.manifest(), from: peer)
        #expect(throws: Failure.self) {
            try SyncEngine.$willRead.withValue({ throw Failure() }) {
                try device.merge(second.manifest(), from: UUID())
            }
        }
        try device.receive([ids.one, ids.two].map { "body:\($0.uuidString)" }, from: first, peerID: peer)
        #expect(try device.entries().map(\.id) == [ids.one, ids.two])
    }

    @Test func aBackupOfWhatWasDeletedBringsItBackOnEveryDevice() async throws {
        let ids = Library()
        let (device, peer) = (try Device(), try Device())
        defer {
            SyncEngine.discardAll()
            device.cleanUp()
            peer.cleanUp()
        }
        try fill(device, ids)
        try fill(peer, ids)
        let archive = try await BackupManager.shared.createBackup(modelContext: device.context)
        defer { try? FileManager.default.removeItem(at: archive) }
        try DeletionService.delete(try #require(try device.folders().first), in: device.context)
        try device.context.save()
        try peer.merge(device.manifest(), from: UUID())
        #expect(try peer.folders().isEmpty)

        try await BackupManager.shared.restoreBackup(from: archive, modelContext: device.context)
        for _ in 0..<2 {
            for (reader, writer) in [(device, peer), (peer, device)] {
                let id = UUID()
                let manifest = try writer.manifest()
                try reader.merge(manifest, from: id)
                try reader.receive(manifest.entries.map { "body:\($0.id.uuidString)" }, from: writer, peerID: id)
            }
        }
        for device in [device, peer] {
            #expect(try device.folders().map(\.id) == [ids.folder])
            #expect(try device.entries().map(\.id) == [ids.one, ids.two])
            #expect(try device.entries().allSatisfy { $0.folder?.id == ids.folder })
            #expect(try device.notes().map(\.id) == [ids.note])
            #expect(try device.tombstones().isEmpty)
        }
    }
}

// MARK: - From a sync folder

/// Merging what other devices published in a folder: objects come late, one by one or not at all.
@MainActor
@Suite(.serialized) struct FolderMergeTests {
    /// A device's manifest and its objects, by hash, as it would publish them.
    private struct Published {
        var device: DeviceManifest
        var objects: [String: URL] = [:]
    }

    private final class Shared {
        let root = URL.temporaryDirectory.appending(path: "Merge-\(UUID().uuidString)", directoryHint: .isDirectory)
        /// What runs download, until the library takes it.
        var downloads: URL { root.appending(path: "downloads", directoryHint: .isDirectory) }
        var folder: SyncFolder { SyncFolder(root: root) }
        init() throws { try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true) }
        func leftovers() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: downloads.path) }
        deinit { try? FileManager.default.removeItem(at: root) }

        func put(_ published: Published, where included: (String) -> Bool = { _ in true }) async throws {
            for (hash, file) in published.objects where included(hash) {
                try await folder.putObject(hash, from: file)
            }
        }
    }

    private func publish(_ device: Device, sharesAudio: Bool = true) throws -> Published {
        let entries = try device.entries()
        let audio = sharesAudio ? Set(entries.compactMap { $0.localAudioState == .available ? $0.audioHash : nil }) : []
        let manifest = try #require(SyncManifest.build(from: device.context, sharedAudio: audio))
        var published = Published(
            device: DeviceManifest(
                header: .init(
                    libraryID: UUID(), deviceID: UUID(), deviceName: "Peer", generation: 1, publishedAt: .now),
                manifest: try JSONDecoder().decode(SyncManifest.self, from: JSONEncoder().encode(manifest))))
        func add(_ hash: String?, _ name: String) throws {
            if let hash { published.objects[hash] = try device.resource(named: name) }
        }
        for folder in try device.folders() {
            if let name = folder.coverImageName {
                published.objects[try #require(folder.coverHash)] = try #require(
                    CoverImageManager.shared.getURL(for: name))
            }
            guard let payload = try folder.bookDataPayload() else { continue }
            try add(folder.bookDataHash, "bookdata:\(folder.id.uuidString)")
            for resource in payload.resources {
                try add(resource.hash, "bookres:\(folder.id.uuidString):\(resource.hash)")
            }
        }
        for entry in entries {
            let id = entry.id.uuidString
            if entry.contentKind == .document {
                try add(entry.documentHash, "doc:\(id)")
            } else {
                try add(entry.bodyHash, "body:\(id)")
            }
            if entry.tokens != nil { try add(entry.tokensHash, "tokens:\(id)") }
            if entry.localAudioState == .available { try add(entry.audioHash, "audio:\(id)") }
        }
        return published
    }

    private func run(
        _ device: Device, _ shared: Shared, _ published: Published, fetchesAudio: Bool = true
    ) async throws -> FolderMerge.Missing {
        var merge = FolderMerge(folder: shared.folder, context: device.context, books: device.storage)
        merge.fetchesMissingAudio = fetchesAudio
        merge.downloads = shared.downloads
        // However a run ends.
        defer { #expect((try? shared.leftovers()) == []) }
        return try await merge.run([published.device])
    }

    /// An entry of "alpha beta gamma", with audio of these bytes if any.
    @discardableResult
    private func addEntry(to device: Device, id: UUID = UUID(), audio: String? = nil) throws -> Koro.Entry {
        let entry = Entry(id: id, title: "Entry", body: "alpha beta gamma")
        entry.recordBodyIdentity()
        entry.bodyHash = FileHashing.sha256(string: entry.body)
        entry.version = 1
        if let audio { try setAudio(audio, of: entry, on: device) }
        device.context.insert(entry)
        try device.context.save()
        return entry
    }

    private func setAudio(_ bytes: String, of entry: Koro.Entry, on device: Device) throws {
        let file = device.track(URL.documentsDirectory.appending(path: "\(UUID().uuidString).m4a"))
        try Data(bytes.utf8).write(to: file)
        entry.audioFileURL = file
        entry.localAudioState = .available
        try entry.timeAudio(hash: FileHashing.sha256(string: bytes))
        entry.audioOrigin = SpeechInput.origin(
            textIdentity: entry.textIdentity, voice: "af_heart", speed: 1, modelVersion: bytes)
    }

    private func bytes(of entry: Koro.Entry) -> String? {
        AudioLibrary.existingFile(for: entry).flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    @Test func aBookArrivesFromTheFolderAndIsNotAskedForAgain() async throws {
        let (a, b, shared) = (try Device(), try Device(), try Shared())
        defer { for device in [a, b] { device.cleanUp() } }
        let book = try await a.importBook()
        let published = try publish(a)
        try await shared.put(published)
        #expect(try await run(b, shared, published).isEmpty)
        #expect(try b.folders().map(\.id) == [book.id])
        #expect(try b.entries().map(\.documentHash) == a.entries().map(\.documentHash))
        #expect(try b.folders().first?.bookDataPayload() == book.bookDataPayload())

        // With every object gone, a run that needs nothing misses nothing.
        try FileManager.default.removeItem(at: shared.root.appending(path: "objects"))
        #expect(try await run(b, shared, published).isEmpty)
    }

    @Test func aBookWaitsForItsLastObjectOverRuns() async throws {
        let (a, b, shared) = (try Device(), try Device(), try Shared())
        defer { for device in [a, b] { device.cleanUp() } }
        try await a.importBook()
        // Another entry does not wait for the book.
        let single = try addEntry(to: a)
        let published = try publish(a)
        let late = try #require(try a.entries().compactMap(\.documentHash).last)
        try await shared.put(published) { $0 != late }
        #expect(try await run(b, shared, published) == [late: .missing(late)])
        #expect(try b.folders().isEmpty && b.entries().map(\.id) == [single.id])
        #expect(!FileManager.default.fileExists(atPath: b.storage.staging.path))

        try await shared.put(published)
        #expect(try await run(b, shared, published).isEmpty)
        #expect(try b.folders().count == 1 && b.entries().count == 3)
    }

    @Test func aNewEntryComesWithItsTextFirstAndItsAudioWhenThatArrives() async throws {
        let (a, b, shared) = (try Device(), try Device(), try Shared())
        defer { for device in [a, b] { device.cleanUp() } }
        let hash = try #require(try addEntry(to: a, audio: "speech").audioHash)
        let published = try publish(a)
        try await shared.put(published) { $0 != hash }
        #expect(Set(try await run(b, shared, published).keys) == [hash])
        let entry = try #require(try b.entries().first)
        #expect(entry.body == "alpha beta gamma" && entry.audioHash == hash && entry.timingsAreCurrent)
        #expect(entry.localAudioState == .missing)

        try await shared.put(published)
        #expect(try await run(b, shared, published, fetchesAudio: false).isEmpty)
        #expect(entry.localAudioState == .missing)
        #expect(try await run(b, shared, published).isEmpty)
        #expect(entry.localAudioState == .available && bytes(of: entry) == "speech")
        if let url = entry.audioFileURL { _ = b.track(AudioLibrary.file(of: url)) }

        // Freed audio is not fetched back.
        try AudioLibrary.freeNow(entry)
        #expect(try await run(b, shared, published).isEmpty)
        #expect(entry.localAudioState == .evicted)
    }

    /// Peer sync left such a chapter without audio for good, and took no later change of it.
    @Test func aBooksChapterFreedBeforeItWasSharedComesWithItsText() async throws {
        let (a, b, shared) = (try Device(), try Device(), try Shared())
        defer { for device in [a, b] { device.cleanUp() } }
        try await a.importBook()
        let chapter = try #require(try a.entries().first)
        try setAudio("speech", of: chapter, on: a)
        chapter.markAsUpdated()
        try AudioLibrary.freeNow(chapter)
        var published = try publish(a)
        try await shared.put(published)
        _ = try await run(b, shared, published)
        let received = try #require(try b.entries().first { $0.id == chapter.id })
        #expect(received.version == chapter.version && received.audioHash == chapter.audioHash)
        #expect(received.localAudioState == .missing && received.timingsAreCurrent)

        chapter.title = "Renamed"
        chapter.markAsUpdated()
        published = try publish(a)
        try await shared.put(published)
        _ = try await run(b, shared, published)
        #expect(received.title == "Renamed")
    }

    @Test(arguments: [true, false]) func newAudioReplacesTheOldOnlyWhenItIsHereOrWasNeverShared(shares: Bool)
        async throws
    {
        let (a, b, shared) = (try Device(), try Device(), try Shared())
        defer { for device in [a, b] { device.cleanUp() } }
        let theirs = try addEntry(to: a, audio: "new")
        theirs.title = "Edited"
        theirs.markAsUpdated()
        let ours = try addEntry(to: b, id: theirs.id, audio: "old")
        let hash = try #require(theirs.audioHash)
        let published = try publish(a, sharesAudio: shares)
        try await shared.put(published) { $0 != hash }
        _ = try await run(b, shared, published)
        if shares {
            // It is on its way: what plays here stays until then.
            #expect(ours.title == "Entry" && bytes(of: ours) == "old")
        } else {
            #expect(ours.title == "Edited" && ours.audioHash == hash && ours.version == theirs.version)
            #expect(ours.localAudioState == .missing && ours.timingsAreCurrent && bytes(of: ours) == nil)
        }
        try await shared.put(published)
        #expect(try await run(b, shared, published).isEmpty)
        #expect(ours.title == "Edited" && bytes(of: ours) == "new" && ours.localAudioState == .available)
        if let url = ours.audioFileURL { _ = b.track(AudioLibrary.file(of: url)) }
    }

    /// Not shared when its record was published, but in the folder now and still in iCloud only.
    @Test func audioHereStaysWhileUnsharedAudioIsOnItsWay() async throws {
        let (a, b, shared) = (try Device(), try Device(), try Shared())
        defer { for device in [a, b] { device.cleanUp() } }
        let theirs = try addEntry(to: a, audio: "new")
        theirs.markAsUpdated()
        let ours = try addEntry(to: b, id: theirs.id, audio: "old")
        let hash = try #require(theirs.audioHash)
        let published = try publish(a, sharesAudio: false)
        try await shared.put(published)
        var folder = shared.folder
        folder.isLocal = { $0.lastPathComponent != hash }
        var merge = FolderMerge(folder: folder, context: b.context, books: b.storage)
        (merge.timeout, merge.audioTimeout) = (.milliseconds(300), .milliseconds(300))
        #expect(try await merge.run([published.device]) == [hash: .notDownloaded(hash)])
        #expect(bytes(of: ours) == "old" && ours.version == 1)

        #expect(try await run(b, shared, published).isEmpty)
        #expect(bytes(of: ours) == "new" && ours.version == theirs.version)
        if let url = ours.audioFileURL { _ = b.track(AudioLibrary.file(of: url)) }
    }

    /// Without a network the wait is one timeout, not one for every object, and what is here is taken.
    @Test func objectsThatDoNotArriveAreWaitedForTogether() async throws {
        let (a, b, shared) = (try Device(), try Device(), try Shared())
        defer { for device in [a, b] { device.cleanUp() } }
        var bodies: [String] = []
        for index in 0..<20 {
            let entry = try addEntry(to: a)
            entry.replaceBody("text \(index)")
            entry.recordBodyIdentity()
            bodies.append(FileHashing.sha256(string: entry.body))
            entry.bodyHash = bodies[index]
        }
        try a.context.save()
        let published = try publish(a)
        try await shared.put(published)
        let here = bodies[7]
        var folder = shared.folder
        folder.isLocal = { $0.lastPathComponent == here }
        var merge = FolderMerge(folder: folder, context: b.context, books: b.storage)
        merge.timeout = .seconds(1)
        let start = ContinuousClock.now
        #expect(try await merge.run([published.device]).count == 19)
        #expect(ContinuousClock.now - start < .seconds(10))
        #expect(try b.entries().map(\.body) == ["text 7"])
    }

    /// The text was edited there and brought back: the audio is gone, and the text is the one here.
    @Test func audioDroppedByAnEditThatWasTakenBackIsDroppedHereToo() async throws {
        let (a, b, shared) = (try Device(), try Device(), try Shared())
        defer { for device in [a, b] { device.cleanUp() } }
        let theirs = try addEntry(to: a, audio: "speech")
        let ours = try addEntry(to: b, id: theirs.id, audio: "speech")
        for text in ["alpha", "alpha beta gamma"] {
            try AudioLibrary.changeText(of: theirs, to: text)
            theirs.markAsUpdated()
        }
        theirs.title = "Renamed"
        try a.context.save()
        let published = try publish(a)
        try await shared.put(published)
        #expect(try await run(b, shared, published).isEmpty)
        #expect(ours.title == "Renamed" && ours.version == theirs.version && ours.body == "alpha beta gamma")
        #expect(ours.audioHash == nil && ours.audioFileURL == nil && ours.localAudioState == .none)
    }

    @Test func aCoverThatComesLateIsAskedForAgainAndTheOldOneStaysMeanwhile() async throws {
        let (a, b, shared) = (try Device(), try Device(), try Shared())
        let covers = URL.documentsDirectory.appending(path: "Covers")
        try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
        defer { for device in [a, b] { device.cleanUp() } }
        func cover(_ bytes: String, of folder: Folder, on device: Device) throws {
            let name = "\(UUID().uuidString).jpg"
            try Data(bytes.utf8).write(to: device.track(covers.appending(path: name)))
            folder.coverImageName = name
            folder.coverHash = FileHashing.sha256(string: bytes)
        }
        let id = UUID()
        let (theirs, ours) = (Folder(id: id, name: "New name"), Folder(id: id, name: "Folder"))
        try cover("new", of: theirs, on: a)
        try cover("old", of: ours, on: b)
        theirs.markAsUpdated()
        a.context.insert(theirs)
        b.context.insert(ours)
        try a.context.save()
        try b.context.save()
        let old = ours.coverImageName
        let hash = try #require(theirs.coverHash)

        let published = try publish(a)
        #expect(Set(try await run(b, shared, published).keys) == [hash])
        #expect(ours.name == "New name" && ours.coverImageName == old)
        // What this device publishes meanwhile names the new cover, not the old.
        #expect(try b.manifest().folders.first?.coverHash == hash)

        try await shared.put(published)
        #expect(try await run(b, shared, published).isEmpty)
        #expect(ours.coverHash == hash && ours.awaitedCoverHash == nil && ours.coverImageName != old)
        let name = try #require(ours.coverImageName)
        #expect(try Data(contentsOf: b.track(covers.appending(path: name))) == Data("new".utf8))
    }

    /// The merge itself saves first, then each record once its last object is here.
    @Test(arguments: [1, 2]) func aLibraryThatCannotBeSavedFailsTheRun(failing: Int) async throws {
        let (a, b, shared) = (try Device(), try Device(), try Shared())
        defer {
            SyncEngine.willSave = nil
            for device in [a, b] { device.cleanUp() }
        }
        try addEntry(to: a)
        let published = try publish(a)
        try await shared.put(published)
        // Sync suites share the hook and run at the same time as this one waits: only this test's saves count.
        let ownTest = Test.current?.id
        var saves = 0
        SyncEngine.willSave = {
            guard Test.current?.id == ownTest else { return }
            saves += 1
            if saves == failing { throw Failure() }
        }
        await #expect(throws: Failure.self) { try await run(b, shared, published) }
        #expect(saves == failing)
        SyncEngine.willSave = nil
        #expect(try await run(b, shared, published).isEmpty)
        #expect(try b.entries().map(\.body) == ["alpha beta gamma"])
        #expect(!b.context.hasChanges)
    }

    /// The store still names the old file when a save fails, and the app may end then.
    @Test func replacedAudioIsDeletedOnlyOnceTheLibraryIsSaved() async throws {
        let (a, b, shared) = (try Device(), try Device(), try Shared())
        defer {
            SyncEngine.willSave = nil
            for device in [a, b] { device.cleanUp() }
        }
        let theirs = try addEntry(to: a, audio: "new")
        theirs.version = 3
        try a.context.save()
        let mine = try addEntry(to: b, id: theirs.id, audio: "old")
        // The name audio from the folder gets.
        let old = b.track(URL.documentsDirectory.appending(path: "\(theirs.id.uuidString).m4a"))
        try Data("old".utf8).write(to: old)
        mine.audioFileURL = old
        try b.context.save()
        let published = try publish(a)
        try await shared.put(published)
        let ownTest = Test.current?.id
        var saves = 0
        SyncEngine.willSave = {
            guard Test.current?.id == ownTest else { return }
            saves += 1
            if saves == 2 { throw Failure() }
        }
        await #expect(throws: Failure.self) { try await run(b, shared, published) }
        SyncEngine.willSave = nil
        #expect(try String(contentsOf: old, encoding: .utf8) == "old")

        // The library as the store has it.
        b.context.rollback()
        #expect(try await run(b, shared, published).isEmpty)
        let entry = try #require(try b.entries().first)
        if let url = entry.audioFileURL { _ = b.track(AudioLibrary.file(of: url)) }
        #expect(bytes(of: entry) == "new" && entry.version == 3)
        #expect(!FileManager.default.fileExists(atPath: old.path))
        // Nor is the file of the run that was not saved left over: nothing would ever name it.
        let files = try FileManager.default.contentsOfDirectory(atPath: URL.documentsDirectory.path)
            .filter { $0.contains(entry.id.uuidString) }
        #expect(files == [entry.audioFileURL?.lastPathComponent])
    }

    @Test func aChosenFileOfADeletedEntryGoesOnlyOnceTheLibraryIsSaved() async throws {
        let (a, b, shared) = (try Device(), try Device(), try Shared())
        defer {
            SyncEngine.willSave = nil
            for device in [a, b] { device.cleanUp() }
        }
        let theirs = try addEntry(to: a)
        let mine = try addEntry(to: b, id: theirs.id)
        let chosen = ChosenAudioFile(entryID: mine.id, originalName: "a.mp3", fileExtension: "mp3")
        try FileManager.default.createDirectory(at: ChosenAudioFile.directory, withIntermediateDirectories: true)
        let copy = b.track(chosen.copyURL())
        try Data("x".utf8).write(to: copy)
        b.context.insert(chosen)
        try b.context.save()
        try DeletionService.delete(theirs, in: a.context)
        try a.context.save()
        let published = try publish(a)
        let ownTest = Test.current?.id
        SyncEngine.willSave = { if Test.current?.id == ownTest { throw Failure() } }
        await #expect(throws: Failure.self) { try await run(b, shared, published) }
        SyncEngine.willSave = nil
        #expect(FileManager.default.fileExists(atPath: copy.path))

        // The library as the store has it.
        b.context.rollback()
        _ = try await run(b, shared, published)
        #expect(try b.entries().isEmpty && !FileManager.default.fileExists(atPath: copy.path))
    }

    @Test func aBookThatCannotBeSavedFailsTheRunAndLeavesNothing() async throws {
        let (a, b, shared) = (try Device(), try Device(), try Shared())
        defer {
            SyncEngine.willSave = nil
            for device in [a, b] { device.cleanUp() }
        }
        try await a.importBook()
        let published = try publish(a)
        try await shared.put(published)
        let ownTest = Test.current?.id
        var saves = 0
        SyncEngine.willSave = {
            guard Test.current?.id == ownTest else { return }
            saves += 1
            if saves == 2 { throw Failure() }
        }
        await #expect(throws: Failure.self) { try await run(b, shared, published) }
        SyncEngine.willSave = nil
        #expect(try b.folders().isEmpty && b.entries().isEmpty)
        #expect(try await run(b, shared, published).isEmpty)
        #expect(try b.entries().count == 2)
    }

    @Test func anEditMadeWhileATextIsOnItsWayIsNotOverwritten() async throws {
        let (a, b) = (try Device(), try Device())
        defer { for device in [a, b] { device.cleanUp() } }
        let theirs = try addEntry(to: a)
        let ours = try addEntry(to: b, id: theirs.id)
        theirs.replaceBody("theirs")
        theirs.bodyHash = FileHashing.sha256(string: "theirs")
        theirs.markAsUpdated()
        let peer = UUID()
        try await SyncEngine.separately(books: b.storage) {
            try SyncEngine.merge(published: a.manifest(), by: peer, context: b.context)
            let need = try #require(SyncEngine.needs(from: peer).first)
            #expect(need.name.hasPrefix("body:"))
            for _ in 0..<2 {
                ours.title = "Mine"
                ours.markAsUpdated()
            }
            SyncEngine.handleReceivedResource(
                name: need.name, at: try a.resource(named: need.name), from: peer, context: b.context)
        }
        #expect(ours.title == "Mine" && ours.body == "alpha beta gamma" && ours.version == 3)
    }

    /// Fails the reads of a run one after another, each on a library of its own: `prepare` fills it, `check` looks at it
    /// after the failure and after the run that follows. Returns how many reads a run makes.
    private func failEachRead(
        of published: Published, in shared: Shared, prepare: (Device) throws -> Void = { _ in },
        afterFailure: (Device) throws -> Void, afterRetry: (Device) throws -> Void
    ) async throws -> Int {
        var failing = 0
        while true {
            failing += 1
            let device = try Device()
            defer { device.cleanUp() }
            try prepare(device)
            try device.context.save()
            var reads = 0
            do {
                try await SyncEngine.$willRead.withValue({
                    reads += 1
                    if reads == failing { throw Failure() }
                }) { _ = try await run(device, shared, published) }
                #expect(reads < failing, "read \(failing) failed and the run did not")
                return reads
            } catch is Failure {}
            try afterFailure(device)
            #expect(try await run(device, shared, published).isEmpty)
            try afterRetry(device)
        }
    }

    @Test(arguments: [false, true]) func anEntryWaitsForTheNextSyncWhenAReadFails(isHere: Bool) async throws {
        let (a, shared) = (try Device(), try Shared())
        defer { a.cleanUp() }
        let theirs = try addEntry(to: a)
        let folder = Folder(name: "Folder")
        a.context.insert(folder)
        theirs.folder = folder
        theirs.replaceBody("beta, then alpha")
        theirs.bodyHash = FileHashing.sha256(string: theirs.body)
        theirs.markAsUpdated()
        a.context.insert(
            Note(entryId: theirs.id, quote: "alpha", comment: "Theirs", range: NSRange(location: 11, length: 5)))
        try a.context.save()
        let published = try publish(a)
        try await shared.put(published)
        let reads = try await failEachRead(of: published, in: shared) {
            if isHere { try addEntry(to: $0, id: theirs.id) }
        } afterFailure: {
            let (bodies, notes) = (try $0.entries().map(\.body), try $0.notes())
            #expect(bodies == (isHere ? ["alpha beta gamma"] : []))
            #expect(notes.isEmpty)
        } afterRetry: {
            let (entries, notes) = (try $0.entries(), try $0.notes())
            let entry = try #require(entries.first)
            #expect(entries.count == 1 && entry.body == theirs.body && entry.version == theirs.version)
            #expect(entry.folder?.id == folder.id)
            #expect(notes.map(\.rangeLocation) == [11])
        }
        // The merge's own, then those of the entry.
        #expect(reads > 1)
    }

    /// One entry is deleted by the merge, and a note comes to another.
    @Test func aMergeWhoseReadFailsLeavesNothingPending() async throws {
        let (a, shared) = (try Device(), try Shared())
        defer { a.cleanUp() }
        let (deleted, kept) = (try addEntry(to: a), try addEntry(to: a))
        let (deletedID, keptID) = (deleted.id, kept.id)
        a.context.insert(
            Note(entryId: kept.id, quote: "beta", comment: "Theirs", range: NSRange(location: 6, length: 4)))
        try DeletionService.delete(deleted, in: a.context)
        let published = try publish(a)
        try await shared.put(published)
        let reads = try await failEachRead(of: published, in: shared) {
            for id in [deletedID, keptID] { try addEntry(to: $0, id: id) }
        } afterFailure: {
            let count = try $0.entries().count
            #expect(!$0.context.hasChanges && count == 2)
        } afterRetry: {
            let (entries, notes, tombstones) = (try $0.entries(), try $0.notes(), try $0.tombstones())
            #expect(entries.map(\.id) == [keptID] && notes.count == 1)
            #expect(tombstones.map(\.id) == [deletedID])
        }
        #expect(reads > 1)
    }

    @Test func aBookWaitsForTheNextSyncWhenAReadFails() async throws {
        let (a, shared) = (try Device(), try Shared())
        defer { a.cleanUp() }
        try await a.importBook()
        let published = try publish(a)
        try await shared.put(published)
        let reads = try await failEachRead(of: published, in: shared) {
            // Whole or not at all: only the last read comes after the book is saved.
            let (books, chapters) = (try $0.folders().count, try $0.entries().count)
            #expect(chapters == books * 2)
        } afterRetry: {
            let (books, chapters) = (try $0.folders().count, try $0.entries().count)
            #expect(books == 1 && chapters == 2)
        }
        #expect(reads > 1)
    }

    /// Without its tombstones, an old manifest of a third device would bring the book back.
    @Test func aBookDeletedByAMergeWhoseReadFailsKeepsItsTombstones() async throws {
        let (source, a, shared) = (try Device(), try Device(), try Shared())
        defer { for device in [source, a] { device.cleanUp() } }
        let book = try await source.importBook()
        let ids = Set([book.id] + book.entries.map(\.id))
        try sync(from: source, to: a)
        try DeletionService.delete(try #require(try a.folders().first), in: a.context, books: a.storage)
        let published = try publish(a)
        let expected = Dictionary(uniqueKeysWithValues: try a.tombstones().map { ($0.id, $0.version) })
        #expect(Set(expected.keys) == ids)
        var failuresAfterDeletion = 0
        _ = try await failEachRead(of: published, in: shared) {
            try sync(from: source, to: $0)
        } afterFailure: {
            let (books, tombstones) = (try $0.folders(), try $0.tombstones())
            if books.isEmpty { failuresAfterDeletion += 1 }
            let stored = Dictionary(uniqueKeysWithValues: tombstones.map { ($0.id, $0.version) })
            #expect(stored == (books.isEmpty ? expected : [:]))
        } afterRetry: {
            let (books, tombstones) = (try $0.folders(), try $0.tombstones())
            #expect(books.isEmpty && Set(tombstones.map(\.id)) == ids)
        }
        #expect(failuresAfterDeletion > 0)
    }

    @Test func aRunThatIsCancelledLeavesNothingBehind() async throws {
        let (a, b, shared) = (try Device(), try Device(), try Shared())
        defer { for device in [a, b] { device.cleanUp() } }
        try await a.importBook()
        let published = try publish(a)
        try await shared.put(published)
        let running = Task { try await run(b, shared, published) }
        await Task.yield()
        running.cancel()
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(try b.folders().isEmpty && b.entries().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: b.storage.staging.path))
        #expect(try await run(b, shared, published).isEmpty)
        #expect(try b.entries().count == 2)
    }

    // MARK: What an error stops

    /// The object is the one the record names, and still not what the record needs.
    @Test(arguments: [
        ("text", Data([0xFF, 0xFE, 0xFF])), ("timings", Data("[]".utf8)), ("book data", Data("{}".utf8)),
    ])
    func whatDoesNotFitHoldsBackItsOwnRecordOnly(kind: String, contents: Data) async throws {
        let (a, b, shared) = (try Device(), try Device(), try Shared())
        defer { for device in [a, b] { device.cleanUp() } }
        let fine = try addEntry(to: a)
        let bad: Set<UUID> =
            switch kind {
            case "text": [try addEntry(to: a).id]
            case "timings": [try addEntry(to: a, audio: "speech").id]
            default: Set(try await a.importBook().entries.map(\.id))
            }
        let good = try publish(a)
        let hash = FileHashing.sha256(data: contents)
        let file = a.track(URL.temporaryDirectory.appending(path: UUID().uuidString))
        try contents.write(to: file)
        var manifest = good.device.manifest
        for index in manifest.entries.indices where bad.contains(manifest.entries[index].id) {
            if kind == "text" { manifest.entries[index].bodyHash = hash }
            if kind == "timings" { manifest.entries[index].tokensHash = hash }
        }
        if kind == "book data" {
            for index in manifest.folders.indices { manifest.folders[index].bookDataHash = hash }
        }
        var published = good
        published.device = DeviceManifest(header: good.device.header, manifest: manifest)
        published.objects[hash] = file
        try await shared.put(published)
        #expect(try await run(b, shared, published).isEmpty)
        #expect(try b.entries().map(\.id) == [fine.id] && b.folders().isEmpty)

        // Nothing remembers the bad copy: the next sync takes a good one.
        #expect(try await run(b, shared, good).isEmpty)
        #expect(Set(try b.entries().map(\.id)) == bad.union([fine.id]))
    }

    /// The object in the folder is not what its name says.
    @Test(arguments: [false, true]) func aDamagedObjectHoldsBackItsOwnRecordOnly(isInBook: Bool) async throws {
        let (a, b, shared) = (try Device(), try Device(), try Shared())
        defer { for device in [a, b] { device.cleanUp() } }
        let fine = try addEntry(to: a)
        let hash: String
        if isInBook {
            hash = try #require(try await a.importBook().entries.first?.documentHash)
        } else {
            let bad = try addEntry(to: a)
            bad.replaceBody("damaged on the way")
            try a.context.save()
            hash = try #require(bad.bodyHash)
        }
        let published = try publish(a)
        try await shared.put(published)
        let object = shared.root.appending(path: "objects/\(hash.prefix(2))/\(hash)")
        try Data("cut".utf8).write(to: object)
        #expect(try await run(b, shared, published) == [hash: .damaged(hash)])
        #expect(try b.entries().map(\.id) == [fine.id] && b.folders().isEmpty)

        try await shared.put(published)
        #expect(try await run(b, shared, published).isEmpty)
        #expect(try b.entries().count == a.entries().count)
    }

    /// A book waits for its last document when the user stops the sync.
    @Test func aRunStoppedWhileItWaitsRemovesWhatItDownloaded() async throws {
        let (a, b, shared) = (try Device(), try Device(), try Shared())
        defer { for device in [a, b] { device.cleanUp() } }
        try await a.importBook()
        let published = try publish(a)
        try await shared.put(published)
        let late = try #require(try a.entries().compactMap(\.documentHash).last)
        var folder = shared.folder
        folder.isLocal = { $0.lastPathComponent != late }
        let merge = FolderMerge(
            folder: folder, context: b.context, books: b.storage, downloads: shared.downloads)
        let running = Task { try await merge.run([published.device]) }
        let deadline = ContinuousClock.now + .seconds(30)
        while try shared.leftovers().isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try !shared.leftovers().isEmpty)
        running.cancel()
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(try shared.leftovers().isEmpty)
        #expect(try b.folders().isEmpty && !b.context.hasChanges)
    }
}

// MARK: - Whole syncs through a folder

@MainActor
@Suite(.serialized) struct FolderSyncTests {
    /// Devices that share one folder. Each remembers the generation it published, as the app does.
    private final class Group {
        let root = URL.temporaryDirectory.appending(path: "Sync-\(UUID().uuidString)", directoryHint: .isDirectory)
        private(set) var devices: [Device]
        let library: SyncLibrary
        private(set) var identities: [SyncDevice]
        private var unneeded: [Int: FolderCleanup.Unneeded] = [:]
        var folder: SyncFolder { SyncFolder(root: root) }

        init(_ count: Int) async throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            devices = try (0..<count).map { _ in try Device() }
            let library = try await SyncFolder(root: root).createLibrary()
            self.library = library
            identities = (0..<count).map {
                SyncDevice(libraryID: library.libraryID, deviceID: UUID(), name: "Device \($0)")
            }
        }

        @discardableResult
        func sync(
            _ index: Int, cleansUpNow: Bool = false, forgets: Int? = nil,
            forgetsAnyway: Bool = false,
            didPut: @escaping (Int, Int) -> Void = { _, _ in }
        ) async throws -> FolderSync.Outcome {
            let device = devices[index]
            let outcome = try await FolderSync(
                folder: folder, context: device.context, device: identities[index], books: device.storage,
                unneeded: unneeded[index] ?? .init(), cleansUpNow: cleansUpNow,
                forgets: forgets.map { identities[$0].deviceID },
                forgetsAnyway: forgetsAnyway,
                didPut: didPut
            ).run()
            identities[index].generation = outcome.published.generation
            if let cleanup = outcome.cleanup { unneeded[index] = cleanup.unneeded }
            for entry in try device.entries() {
                if let url = entry.audioFileURL { _ = device.track(AudioLibrary.file(of: url)) }
            }
            return outcome
        }

        /// The device's library is lost, and what it knows of the folder stays.
        func eraseLibrary(of index: Int) throws {
            devices[index].cleanUp()
            devices[index] = try Device()
        }

        func manifest(of index: Int) async throws -> DeviceManifest? {
            try await folder.manifests(of: library.libraryID, except: UUID()).devices
                .first { $0.header.deviceID == identities[index].deviceID }
        }

        func objects() throws -> Set<String> {
            let files = FileManager.default.enumerator(
                at: root.appending(path: "objects"), includingPropertiesForKeys: nil)
            return Set((files?.allObjects as? [URL] ?? []).map(\.lastPathComponent).filter { $0.count == 64 })
        }

        func cleanUp() {
            for device in devices { device.cleanUp() }
            try? FileManager.default.removeItem(at: root)
        }
    }

    @discardableResult
    private func addEntry(_ title: String = "Entry", to device: Device, audio: String? = nil) throws -> Koro.Entry {
        let entry = Entry(title: title, body: "alpha beta gamma")
        entry.recordBodyIdentity()
        entry.version = 1
        if let audio {
            let file = device.track(URL.documentsDirectory.appending(path: "\(UUID().uuidString).m4a"))
            try Data(audio.utf8).write(to: file)
            entry.audioFileURL = file
            entry.localAudioState = .available
            try entry.timeAudio(hash: FileHashing.sha256(string: audio))
            entry.audioOrigin = SpeechInput.origin(
                textIdentity: entry.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
        }
        device.context.insert(entry)
        try device.context.save()
        return entry
    }

    private func summary(_ device: Device) throws -> [String] {
        try device.folders().map { "\($0.id) \($0.name) \($0.bookDataHash ?? "-") v\($0.version)" }.sorted()
            + device.entries().map {
                "\($0.id) \($0.title) \($0.bodyHash ?? "-") \($0.documentHash ?? "-") \($0.audioHash ?? "-") v\($0.version)"
            }.sorted()
    }

    @Test func aSyncThatCannotReadTheLibraryPublishesNothing() async throws {
        let group = try await Group(2)
        defer { group.cleanUp() }
        try addEntry("Theirs", to: group.devices[0])
        try await group.sync(0)
        try addEntry("Mine", to: group.devices[1])
        // The first read of the merge, and one when its entry has come.
        for failing in [1, 9] {
            var reads = 0
            await #expect(throws: Failure.self) {
                try await SyncEngine.$willRead.withValue({
                    reads += 1
                    if reads == failing { throw Failure() }
                }) { _ = try await group.sync(1) }
            }
            #expect(try await group.manifest(of: 1) == nil)
        }
        try await group.sync(1)
        #expect(try await group.manifest(of: 1)?.manifest.entries.count == 2)
    }

    // MARK: A library that was lost

    @Test func whatALostLibraryCannotTakeBackYetStaysPublished() async throws {
        let group = try await Group(1)
        defer { group.cleanUp() }
        let book = try await group.devices[0].importBook()
        let sound = try addEntry("Sound", to: group.devices[0], audio: "speech")
        let text = try addEntry("Text", to: group.devices[0])
        text.body = "other words"
        text.recordBodyIdentity()
        text.version = 2
        let note = Note(entryId: text.id, quote: "other", comment: "Mine", range: NSRange(location: 0, length: 5))
        group.devices[0].context.insert(note)
        let deleted = try addEntry("Deleted", to: group.devices[0])
        try await group.sync(0)
        try DeletionService.delete(deleted, in: group.devices[0].context)
        try group.devices[0].context.save()
        try await group.sync(0)
        let before = try summary(group.devices[0])
        let published = try #require(try await group.manifest(of: 0)?.manifest)
        let late = try [#require(book.bookDataHash), #require(text.bodyHash), #require(sound.audioHash)]
        let aside = group.root.appending(path: "aside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)
        for hash in late {
            try FileManager.default.moveItem(at: object(hash, in: group), to: aside.appending(path: hash))
        }

        try group.eraseLibrary(of: 0)
        for _ in 0..<2 {
            let outcome = try await group.sync(0, cleansUpNow: true)
            #expect(outcome.isIncomplete)
            #expect(try group.devices[0].entries().map(\.title) == ["Sound"])
            let now = try #require(try await group.manifest(of: 0)?.manifest)
            #expect(Set(now.entries.map(\.id)) == Set(published.entries.map(\.id)))
            #expect(now.folders.map(\.id) == published.folders.map(\.id))
            #expect(now.folders.first?.bookResources == published.folders.first?.bookResources)
            #expect(now.notes?.map(\.id) == published.notes?.map(\.id))
            #expect(outcome.cleanup?.deleted == 0 && outcome.cleanup?.remaining == 0)
        }

        for hash in late {
            try FileManager.default.moveItem(at: aside.appending(path: hash), to: object(hash, in: group))
        }
        try await group.sync(0)
        #expect(try summary(group.devices[0]) == before)
        #expect(try group.devices[0].context.fetch(FetchDescriptor<Note>()).map(\.comment) == ["Mine"])
        #expect(try await group.sync(0).isIncomplete == false)
    }

    @Test func audioThatALostLibraryTookBackWithoutComesLater() async throws {
        let group = try await Group(1)
        defer { group.cleanUp() }
        let hash = try #require(try addEntry("Sound", to: group.devices[0], audio: "speech").audioHash)
        try await group.sync(0)
        try group.eraseLibrary(of: 0)
        // Not whole yet, as far as this device can tell.
        let object = object(hash, in: group)
        try Data("spe".utf8).write(to: object)
        try await group.sync(0)
        #expect(try group.devices[0].entries().map(\.localAudioState) == [.missing])
        try Data("speech".utf8).write(to: object)
        try await group.sync(0)
        #expect(try group.devices[0].entries().map(\.localAudioState) == [.available])
    }

    /// Restored from an old backup: the versions are the same, and the dated fields are not.
    @Test func laterFieldsThisDevicePublishedAreNotReplacedByOlderOnes() async throws {
        let group = try await Group(1)
        defer { group.cleanUp() }
        let entry = try addEntry(to: group.devices[0])
        let (id, updatedAt) = (entry.id, entry.updatedAt)
        entry.mergeFinished(at: .now, updatedAt: .now)
        try group.devices[0].context.save()
        try await group.sync(0)

        try group.eraseLibrary(of: 0)
        let restored = Entry(id: id, title: "Entry", body: "alpha beta gamma")
        restored.recordBodyIdentity()
        (restored.version, restored.updatedAt) = (1, updatedAt)
        group.devices[0].context.insert(restored)
        try group.devices[0].context.save()
        try await group.sync(0)
        #expect(restored.finishedAt != nil)
        #expect(try await group.manifest(of: 0)?.manifest.entries.first?.finishedAt != nil)
    }

    /// iCloud can bring this device's own newer manifest only while it syncs a library restored from an old backup.
    @Test func itsOwnManifestThatComesDuringTheSyncIsMergedFirst() async throws {
        let group = try await Group(1)
        defer { group.cleanUp() }
        let file = group.root.appending(path: "devices/\(group.identities[0].deviceID.uuidString).json")
        try addEntry("First", to: group.devices[0])
        try await group.sync(0)
        let older = try Data(contentsOf: file)
        try addEntry("Second", to: group.devices[0])
        try await group.sync(0)
        let newer = try Data(contentsOf: file)

        try group.eraseLibrary(of: 0)
        try older.write(to: file)
        let third = try addEntry("Third", to: group.devices[0])
        third.body = "a text the folder does not have"
        third.recordBodyIdentity()
        try group.devices[0].context.save()
        var came = false
        try await group.sync(0) { _, _ in
            guard !came else { return }
            came = true
            #expect(throws: Never.self) { try newer.write(to: file) }
        }
        #expect(came)
        #expect(Set(try group.devices[0].entries().map(\.title)) == ["First", "Second", "Third"])
        #expect(try await group.manifest(of: 0)?.manifest.entries.count == 3)
    }

    @Test func aDeletionThatWaitsForAScreenStaysPublished() async throws {
        let group = try await Group(1)
        defer { group.cleanUp() }
        let entry = try addEntry(to: group.devices[0])
        let id = entry.id
        try await group.sync(0)
        try DeletionService.delete(entry, in: group.devices[0].context)
        try group.devices[0].context.save()
        try await group.sync(0)

        // Lost, and brought back by an old backup.
        try group.eraseLibrary(of: 0)
        let restored = Entry(id: id, title: "Entry", body: "alpha beta gamma")
        restored.recordBodyIdentity()
        restored.version = 1
        group.devices[0].context.insert(restored)
        try group.devices[0].context.save()
        var hold: ItemsInUse.Hold? = ItemsInUse.Hold([id])
        for _ in 0..<2 {
            try await group.sync(0)
            let manifest = try #require(try await group.manifest(of: 0)?.manifest)
            #expect(manifest.entries.isEmpty && manifest.tombstones.map(\.id) == [id])
            #expect(try group.devices[0].entries().count == 1 && hold != nil)
        }
        hold = nil
        try await group.sync(0)
        #expect(try group.devices[0].entries().isEmpty)
    }

    @Test func aBookThatCameBackAfterItsDeletionIsPublishedWhole() async throws {
        let group = try await Group(3)
        defer { group.cleanUp() }
        let (mac, phone, pad) = (group.devices[0], group.devices[1], group.devices[2])
        try await mac.importBook()
        for index in [0, 1] { try await group.sync(index) }
        let theirs = try #require(try phone.folders().first)
        try DeletionService.delete(theirs, in: phone.context, books: phone.storage)
        try phone.context.save()
        try await group.sync(1)
        // Changed on the Mac more than once: newer than the deletion, and its chapters are not.
        let mine = try #require(try mac.folders().first)
        for name in ["Once", "Twice"] {
            mine.name = name
            mine.markAsUpdated()
        }
        try mac.context.save()
        // iCloud has not brought the deletion to the Mac, which would raise the chapters' versions too.
        let file = group.root.appending(path: "devices/\(group.identities[1].deviceID.uuidString).json")
        let aside = group.root.appending(path: "aside.json")
        try FileManager.default.moveItem(at: file, to: aside)
        try await group.sync(0)
        try FileManager.default.moveItem(at: aside, to: file)
        try await group.sync(1)
        #expect(try phone.folders().map(\.name) == ["Twice"])
        let manifest = try #require(try await group.manifest(of: 1)?.manifest)
        #expect(manifest.entries.count == (try mac.entries().count) && !manifest.entries.isEmpty)
        #expect(manifest.tombstones.isEmpty)

        // The phone's manifest alone is enough for a device without the book.
        try await group.folder.removeManifest(of: group.identities[0].deviceID)
        try await group.sync(2)
        #expect(try pad.folders().map(\.name) == ["Twice"])
        #expect(try pad.entries().count == mac.entries().count)
    }

    @Test func aReadingPlaceWaitsWithItsChapter() async throws {
        let group = try await Group(1)
        defer { group.cleanUp() }
        let device = group.devices[0]
        let book = try await device.importBook()
        let primary = book.entries.first { $0.isPrimary }
        let chapter = try #require(primary)
        chapter.version = 2
        book.setReadingPlace(chapter: chapter, offset: 3)
        try device.context.save()
        try await group.sync(0)
        let previous = try #require(try await group.manifest(of: 0)?.manifest)

        // As an old backup leaves them, with the chapter's record not taken yet.
        chapter.version = 1
        book.readingOffset = 1
        book.readingUpdatedAt = Date(timeIntervalSince1970: 1)
        try device.context.save()
        var publisher = FolderPublisher(folder: group.folder, context: device.context, books: device.storage)
        publisher.previous = previous
        _ = try await publisher.publish(as: group.identities[0])
        let now = try #require(try await group.manifest(of: 0)?.manifest)
        #expect(now.folders.first?.readingPlace?.offset == 3)
        #expect(now.entries.first { $0.id == chapter.id }?.version == 2)
    }

    // MARK: Cleaning up

    @Test func filesStayWhileAnyDeviceNamesThemAndThenForAWeek() async throws {
        let group = try await Group(2)
        defer { group.cleanUp() }
        let (mac, phone) = (group.devices[0], group.devices[1])
        let book = try await mac.importBook()
        try addEntry("Kept", to: mac, audio: "speech")
        for index in [0, 1, 0] { try await group.sync(index) }
        let all = try group.objects()
        // Everything is needed, the book's images included.
        #expect(try await group.sync(0, cleansUpNow: true).cleanup?.remaining == 0)
        #expect(try group.objects() == all && all.count > 6)

        try DeletionService.delete(book, in: mac.context, books: mac.storage)
        try mac.context.save()
        // The phone does not know yet, and still names it.
        #expect(try await group.sync(0, cleansUpNow: true).cleanup?.remaining == 0)
        #expect(try group.objects() == all)
        try await group.sync(1)
        let seen = try #require(try await group.sync(0).cleanup)
        #expect(seen.deleted == 0 && seen.remaining > 0 && !seen.unneeded.since.isEmpty)
        #expect(try group.objects() == all)

        // Not a week later, and a week later, once the device has looked for a while.
        let cleanup = FolderCleanup(folder: group.folder, unneeded: seen.unneeded)
        let (mine, day) = (group.identities[0], TimeInterval(24 * 3600))
        let early = try #require(await cleanup.run(as: mine, local: [], now: .now + 6 * day))
        #expect(early.deleted == 0)
        let opened = try #require(await cleanup.run(as: mine, local: [], now: .now + 8 * day))
        #expect(opened.deleted == 0 && opened.remaining == seen.remaining)
        let late = try #require(
            await FolderCleanup(folder: group.folder, unneeded: opened.unneeded)
                .run(as: mine, local: [], now: .now + 8 * day + 3600))
        #expect(late.deleted == seen.unneeded.since.count && late.remaining == 0 && late.unneeded.since.isEmpty)
        let manifests = [try await group.manifest(of: 0), try await group.manifest(of: 1)].compactMap { $0?.manifest }
        #expect(try group.objects() == FolderCleanup.needed(by: manifests)?.filter { all.contains($0) })

        // The rest is whole: a third device gets it.
        #expect(try await group.sync(1).missing.isEmpty)
        #expect(try phone.entries().map(\.title) == ["Kept"])
        #expect(try phone.entries().first?.localAudioState == .available)
    }

    @Test func theUserNeedNotWaitAndAMistakeHeals() async throws {
        let group = try await Group(2)
        defer { group.cleanUp() }
        let entry = try addEntry("Gone", to: group.devices[0], audio: "other speech")
        let kept = try addEntry("Kept", to: group.devices[0], audio: "speech")
        for index in [0, 1, 0] { try await group.sync(index) }
        try DeletionService.delete(entry, in: group.devices[0].context)
        for index in [0, 1] { try await group.sync(index) }
        let before = try group.objects()
        // Only what the user was shown.
        let found = try #require(try await group.sync(0, cleansUpNow: true).cleanup)
        #expect(found.deleted == 0 && found.remaining > 0)
        let outcome = try #require(try await group.sync(0, cleansUpNow: true).cleanup)
        #expect(outcome.deleted > 0 && outcome.remaining == 0)
        #expect(try group.objects().count == before.count - outcome.deleted)

        // Deleted although it is needed: whoever has it puts it back.
        let hash = try #require(kept.audioHash)
        #expect(await group.folder.deleteObjects([hash]) == [hash])
        try await group.sync(1)
        #expect(try group.objects().contains(hash))
    }

    @Test func nothingIsDeletedWhileItIsNotKnownWhatIsNeeded() async throws {
        let group = try await Group(2)
        defer { group.cleanUp() }
        try await group.devices[0].importBook()
        for index in [0, 1] { try await group.sync(index) }
        var manifest = try #require(try await group.manifest(of: 0)?.manifest)
        #expect(FolderCleanup.needed(by: [manifest])?.isEmpty == false)
        manifest.folders[0].bookResources = nil
        #expect(FolderCleanup.needed(by: [manifest]) == nil)
        let objects = try group.objects()
        // This device's own manifest is not there.
        let stranger = SyncDevice(libraryID: group.library.libraryID, deviceID: UUID(), name: "Stranger")
        #expect(await FolderCleanup(folder: group.folder, isImmediate: true).run(as: stranger, local: []) == nil)
        #expect(try group.objects() == objects)
    }

    @Test func aDeviceIsForgottenOnlyOnceEverythingItSharedIsHereAndItCanComeBack() async throws {
        let group = try await Group(2)
        defer { group.cleanUp() }
        let (mac, phone) = (group.devices[0], group.devices[1])
        let entry = try addEntry("From the phone", to: phone, audio: "speech")
        try await group.sync(1)
        // Its text is not here yet.
        let hash = try #require(entry.bodyHash)
        let object = object(hash, in: group)
        let aside = group.root.appending(path: "aside")
        try FileManager.default.moveItem(at: object, to: aside)
        #expect(try await group.sync(0, forgets: 1).forgetProblem == .hasMore)
        #expect(try await group.manifest(of: 1) != nil)
        try FileManager.default.moveItem(at: aside, to: object)

        let outcome = try await group.sync(0, forgets: 1)
        #expect(outcome.forgetProblem == nil && outcome.devices.isEmpty)
        #expect(try await group.manifest(of: 1) == nil)
        #expect(try mac.entries().map(\.title) == ["From the phone"])
        #expect(try await group.sync(0, cleansUpNow: true).cleanup?.deleted == 0)

        try addEntry("Later", to: phone)
        try await group.sync(1)
        try await group.sync(0)
        #expect(try mac.entries().count == 2)
    }

    /// The merge and the publication take time, and other devices publish meanwhile.
    @Test func whatArrivesDuringTheSyncIsNotDeleted() async throws {
        let group = try await Group(2)
        defer { group.cleanUp() }
        let (mac, phone) = (group.devices[0], group.devices[1])
        try addEntry("Old", to: phone)
        for index in [1, 0] { try await group.sync(index) }
        try addEntry("From the Mac", to: mac, audio: "speech")
        let new = try addEntry("New", to: phone, audio: "new speech")
        var publishing: Task<Void, any Error>?
        let outcome = try await group.sync(0, cleansUpNow: true, forgets: 1) { _, _ in
            if publishing == nil { publishing = Task { try await group.sync(1) } }
        }
        // It may have failed when its manifest went under it: the app would run it again.
        _ = await publishing?.result
        // Whichever came first, nothing of the new entry is gone, and no manifest that was not merged is.
        #expect(try group.objects().contains(try #require(new.audioHash)))
        if outcome.forgetProblem != nil { #expect(try await group.manifest(of: 1) != nil) }
        try await group.sync(1)
        try await group.sync(0)
        #expect(Set(try mac.entries().map(\.title)) == ["Old", "From the Mac", "New"])
    }

    @Test func whatALeftOutRecordNamesIsKept() async throws {
        let group = try await Group(1)
        defer { group.cleanUp() }
        let entry = try addEntry("Damaged", to: group.devices[0], audio: "speech")
        try await group.sync(0)
        let audio = try #require(entry.audioHash)
        try AudioLibrary.freeNow(entry)
        // The text is not what its record says, here and in the folder.
        entry.bodyHash = FileHashing.sha256(string: "something else")
        try group.devices[0].context.save()
        let outcome = try await group.sync(0, cleansUpNow: true)
        #expect(outcome.published.omitted == [entry.id])
        #expect(try group.objects().contains(audio))
    }

    @Test func aDeviceWithARecordingOfItsOwnIsForgottenOnlyIfTheUserAgrees() async throws {
        let group = try await Group(2)
        defer { group.cleanUp() }
        let (mac, phone) = (group.devices[0], group.devices[1])
        let entry = try addEntry("Entry", to: phone)
        for index in [1, 0] { try await group.sync(index) }
        let mine = try #require(try mac.entries().first)
        for (copy, bytes, device) in [(entry, "phone", phone), (mine, "mac", mac)] {
            let file = device.track(URL.documentsDirectory.appending(path: "\(UUID().uuidString).m4a"))
            try Data(bytes.utf8).write(to: file)
            copy.audioFileURL = file
            copy.localAudioState = .available
            try copy.timeAudio(hash: FileHashing.sha256(string: bytes))
            copy.audioOrigin = nil
            copy.markAsUpdated()
        }
        mine.markAsUpdated()
        for device in [mac, phone] { try device.context.save() }
        try await group.sync(1)
        #expect(try await group.sync(0, forgets: 1).forgetProblem == .hasMore)
        #expect(try await group.manifest(of: 1) != nil)
        #expect(try await group.sync(0, forgets: 1, forgetsAnyway: true).forgetProblem == nil)
        #expect(try await group.manifest(of: 1) == nil)
        #expect(mine.audioHash == FileHashing.sha256(string: "mac"))
    }

    @Test func aFolderChangedAfterItsDeletionStaysWithWhatIsInIt() async throws {
        let group = try await Group(3)
        defer { group.cleanUp() }
        let (mac, phone) = (group.devices[0], group.devices[1])
        let folder = Folder(name: "Folder")
        mac.context.insert(folder)
        let entry = try addEntry("In it", to: mac)
        entry.folder = folder
        try mac.context.save()
        for index in [0, 1, 2] { try await group.sync(index) }
        try DeletionService.delete(try #require(try phone.folders().first), in: phone.context)
        try phone.context.save()
        try await group.sync(1)

        // Its properties are open on the Mac: nothing of it goes.
        var hold: ItemsInUse.Hold? = ItemsInUse.Hold([folder.id])
        try await group.sync(0)
        #expect(try mac.folders().count == 1 && mac.entries().count == 1)
        folder.name = "Renamed"
        folder.markAsUpdated()
        try mac.context.save()
        #expect(hold != nil)
        hold = nil
        for index in [0, 1, 2, 0, 1, 2] { try await group.sync(index) }
        for device in group.devices {
            #expect(try device.folders().map(\.name) == ["Renamed"])
            #expect(try device.entries().map(\.title) == ["In it"])
            #expect(try device.entries().first?.folder?.name == "Renamed")
        }
    }

    @Test func theWeekStartsOverWhenAFileIsNeededAgain() {
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let day: TimeInterval = 24 * 3600
        var unneeded = FolderCleanup.Unneeded()
        // The device looks twice a day.
        for look in 0..<14 {
            let hashes: Set<String> = look == 6 ? ["b"] : ["a", "b"]
            #expect(unneeded.update(hashes, now: start + Double(look) * day / 2).isEmpty)
        }
        #expect(unneeded.update(["a", "b"], now: start + 7 * day) == ["b"])
        // After a long gap iCloud gets time to bring what came meanwhile.
        #expect(unneeded.update(["a", "b"], now: start + 20 * day).isEmpty)
        #expect(unneeded.update(["a", "b"], now: start + 20 * day + 60).isEmpty)
        #expect(unneeded.update(["a", "b"], now: start + 20 * day + 3600) == ["a", "b"])
        // A clock set back.
        #expect(unneeded.update(["a"], now: start).isEmpty)
    }

    @Test func devicesEndWithTheSameLibraryAndThenPublishNothing() async throws {
        let group = try await Group(3)
        defer { group.cleanUp() }
        try await group.devices[0].importBook()
        try addEntry("With audio", to: group.devices[1], audio: "speech")
        try addEntry("Text", to: group.devices[2])
        for _ in 0..<2 { for index in 0..<3 { try await group.sync(index) } }

        let states = try group.devices.map(summary)
        #expect(states[0] == states[1] && states[1] == states[2])
        for device in group.devices {
            #expect(try device.entries().count == 4)
            #expect(try device.entries().filter { $0.localAudioState == .available }.count == 1)
        }

        // Nothing changed: no device answers another's manifest with a new one of its own, for ever.
        let objects = try group.objects()
        var generations: [[UInt64]] = []
        for _ in 0..<2 {
            var round: [UInt64] = []
            for index in 0..<3 {
                let outcome = try await group.sync(index)
                #expect(!outcome.isIncomplete && outcome.published.omitted.isEmpty && outcome.devices.count == 2)
                round.append(outcome.published.generation)
            }
            generations.append(round)
        }
        #expect(generations[0] == generations[1])
        #expect(try group.objects() == objects)
    }

    @Test func aDeletionReachesADeviceThatWasAwayAndItsOldManifestBringsNothingBack() async throws {
        let group = try await Group(3)
        defer { group.cleanUp() }
        let entry = try addEntry(to: group.devices[0])
        for index in [0, 1, 2, 0] { try await group.sync(index) }
        try DeletionService.delete(entry, in: group.devices[0].context)
        // The third device's manifest still has the entry.
        for index in [0, 1, 0, 1] { try await group.sync(index) }
        #expect(try group.devices[0].entries().isEmpty && group.devices[1].entries().isEmpty)
        try await group.sync(2)
        #expect(try group.devices[2].entries().isEmpty)
    }

    @Test func audioFreedByItsMakerStillComesFromTheFolder() async throws {
        let group = try await Group(2)
        defer { group.cleanUp() }
        let entry = try addEntry(to: group.devices[0], audio: "speech")
        try await group.sync(0)
        try AudioLibrary.freeNow(entry)
        try await group.sync(0)
        #expect(try await group.manifest(of: 0)?.manifest.entries.first?.audioIsShared == true)
        try await group.sync(1)
        #expect(try group.devices[1].entries().first?.localAudioState == .available)
        #expect(entry.localAudioState == .evicted)
    }

    @Test func aRecordWhoseContentsAreDamagedHereIsLeftOutAndTheRestIsPublished() async throws {
        let group = try await Group(2)
        defer { group.cleanUp() }
        let a = group.devices[0]
        let book = try await a.importBook()
        let sound = try addEntry("Sound", to: a, audio: "speech")
        try addEntry("Fine", to: a)
        // A chapter's document that is not the one its hash names, and an audio file with other bytes.
        try #require(book.entries.first).content?.document = Data("damaged".utf8)
        try Data("other".utf8).write(to: AudioLibrary.file(of: try #require(sound.audioFileURL)))

        let outcome = try await group.sync(0)
        #expect(outcome.published.omitted.contains(book.id))
        let record = try #require(try await group.manifest(of: 0)?.manifest)
        #expect(record.folders.isEmpty && Set(record.entries.map(\.title)) == ["Sound", "Fine"])
        #expect(record.entries.allSatisfy { !$0.audioIsShared })
        try await group.sync(1)
        #expect(try Set(group.devices[1].entries().map(\.title)) == ["Sound", "Fine"])
        // The device that left it out keeps it.
        #expect(try a.folders().count == 1)
    }

    private func object(_ hash: String, in group: Group) -> URL {
        group.root.appending(path: "objects/\(hash.prefix(2))/\(hash)")
    }

    @Test(arguments: ["cut", "SAME SIZE AS THE BODY"]) func aDamagedObjectIsPutAgainByTheDeviceThatHasIt(bytes: String)
        async throws
    {
        let group = try await Group(2)
        defer { group.cleanUp() }
        let entry = try addEntry(to: group.devices[0])
        entry.replaceBody("same size as the body")
        try await group.sync(0)
        let hash = try #require(entry.bodyHash)
        try Data(bytes.utf8).write(to: object(hash, in: group))

        #expect(try await group.sync(1).missing == [hash: .damaged(hash)])
        #expect(try group.devices[1].entries().isEmpty)
        try await group.sync(0)
        #expect(try await group.sync(1).missing.isEmpty)
        #expect(try group.devices[1].entries().map(\.body) == ["same size as the body"])
        #expect(try await group.manifest(of: 1)?.damagedObjects == [])
    }

    @Test func aResourceLostFromTheFolderIsPutAgainThoughTheBooksDataIsThere() async throws {
        let group = try await Group(2)
        defer { group.cleanUp() }
        let book = try await group.devices[0].importBook()
        try await group.sync(0)
        let resource = try #require(try book.bookDataPayload()?.resources.first?.hash)
        try FileManager.default.removeItem(at: object(resource, in: group))
        try await group.sync(1)
        #expect(try group.devices[1].folders().isEmpty)
        try await group.sync(0)
        try await group.sync(1)
        #expect(try group.devices[1].folders().map(\.id) == [book.id])
    }

    @Test func aBookIsPublishedThoughAnotherWithTheSameFilesIsDamaged() async throws {
        let group = try await Group(2)
        defer { group.cleanUp() }
        let a = group.devices[0]
        let books = [try await a.importBook()]
        for folder in books { folder.name = "First" }
        let resource = try #require(try books[0].bookDataPayload()?.resources.first?.hash)
        var second: UUID?
        do {
            var epub = TestEPUB.standard()
            epub.cover = nil
            let url = try epub.write()
            defer { try? FileManager.default.removeItem(at: url) }
            second = try await BookImportService.importBook(from: url, into: a.context, storage: a.storage).folderID
        }
        try FileManager.default.removeItem(at: try #require(a.storage.file(named: resource, of: books[0].id)))
        try await group.sync(0)
        // The other book's copy makes the first whole again, at the latest for the next run.
        try await group.sync(0)
        try await group.sync(1)
        #expect(try Set(group.devices[1].folders().map(\.id)) == [books[0].id, try #require(second)])
    }

    @Test(arguments: [true, false]) func aBookWhoseStoredDataCannotBeReadHoldsBackOnlyItself(contents: Bool)
        async throws
    {
        let group = try await Group(2)
        defer { group.cleanUp() }
        let book = try await group.devices[0].importBook()
        try addEntry("Fine", to: group.devices[0])
        if contents {
            book.bookManifest?.contents = Data("{".utf8)
        } else {
            book.bookManifest?.resources = Data("{".utf8)
        }
        #expect(try await group.sync(0).published.omitted.contains(book.id))
        try await group.sync(1)
        #expect(try group.devices[1].entries().map(\.title) == ["Fine"])
    }

    @Test func anObjectThatCannotBeReadHoldsBackOnlyItsRecord() async throws {
        let group = try await Group(2)
        defer { group.cleanUp() }
        let entry = try addEntry("Unreadable", to: group.devices[0])
        entry.replaceBody("unreadable")
        try addEntry("Fine", to: group.devices[0])
        try await group.sync(0)
        let hash = try #require(entry.bodyHash)
        let file = object(hash, in: group)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        #expect(try await group.sync(1).missing == [hash: .notDownloaded(hash)])
        #expect(try group.devices[1].entries().map(\.title) == ["Fine"])
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(try await group.sync(1).missing.isEmpty)
        #expect(try group.devices[1].entries().count == 2)
    }

    /// The sender names a cover it still waits for itself, with the file name of an older one or none.
    @Test func aCoverThisDeviceHasIsTakenUnderItsOwnName() async throws {
        let group = try await Group(2)
        let covers = URL.documentsDirectory.appending(path: "Covers")
        try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
        defer { group.cleanUp() }
        let (sender, receiver) = (group.devices[0], group.devices[1])
        let hash = FileHashing.sha256(string: "cover")
        let waiting = Folder(name: "Waiting")
        waiting.awaitedCoverHash = hash
        sender.context.insert(waiting)
        let own = Folder(name: "Own")
        own.coverImageName = "\(UUID().uuidString).jpg"
        own.coverHash = hash
        let file = receiver.track(covers.appending(path: try #require(own.coverImageName)))
        try Data("cover".utf8).write(to: file)
        receiver.context.insert(own)
        try await group.sync(0)
        try await group.sync(1)
        let received = try #require(try receiver.folders().first { $0.id == waiting.id })
        let name = try #require(received.coverImageName)
        #expect(name != own.coverImageName && received.coverHash == hash && received.awaitedCoverHash == nil)
        #expect(try Data(contentsOf: receiver.track(covers.appending(path: name))) == Data("cover".utf8))
    }

    @Test func anInterruptedPublicationNamesNothingAndTheNextGoesOn() async throws {
        let group = try await Group(2)
        defer { group.cleanUp() }
        try await group.devices[0].importBook()
        var running: Task<FolderSync.Outcome, any Error>?
        running = Task {
            try await group.sync(0) { done, _ in if done == 2 { running?.cancel() } }
        }
        await #expect(throws: CancellationError.self) { try await running?.value }
        let first = try group.objects()
        #expect(first.count == 2)
        #expect(try await group.manifest(of: 0) == nil)
        try await group.sync(1)
        #expect(try group.devices[1].entries().isEmpty)

        var total = 0
        try await group.sync(0) { _, all in total = all }
        #expect(try group.objects().isSuperset(of: first) && group.objects().count == first.count + total)
        try await group.sync(1)
        #expect(try group.devices[1].folders().count == 1)
    }

    @Test func aChangeDuringPublicationNeverNamesAnObjectThatIsNotThere() async throws {
        let group = try await Group(2)
        defer { group.cleanUp() }
        let entries = try (0..<3).map { try addEntry("Entry \($0)", to: group.devices[0]) }
        for (index, entry) in entries.enumerated() { entry.replaceBody("body \(index)") }
        var edited = false
        try await group.sync(0) { _, _ in
            guard !edited else { return }
            edited = true
            for entry in entries {
                entry.replaceBody("\(entry.body), edited")
                entry.markAsUpdated()
            }
        }
        let manifest = try #require(try await group.manifest(of: 0)?.manifest)
        #expect(manifest.entries.count == 3)
        let objects = try group.objects()
        #expect(manifest.entries.allSatisfy { $0.bodyHash.map(objects.contains) == true })
        try await group.sync(0)
        try await group.sync(1)
        #expect(try Set(group.devices[1].entries().map(\.body)) == Set((0..<3).map { "body \($0), edited" }))
    }

    @Test func aDeviceOfAnotherVersionStopsTheSyncBeforeAnythingChanges() async throws {
        let group = try await Group(2)
        defer { group.cleanUp() }
        try addEntry(to: group.devices[0])
        try await group.sync(0)
        let file = try #require(
            try FileManager.default.contentsOfDirectory(
                at: group.root.appending(path: "devices"), includingPropertiesForKeys: nil
            ).first)
        let text = try String(contentsOf: file, encoding: .utf8)
        try Data(text.replacing("\"syncProtocol\":\(FormatVersions.syncProtocol)", with: "\"syncProtocol\":99").utf8)
            .write(to: file)
        try addEntry("Mine", to: group.devices[1])
        await #expect(throws: FormatVersions.Mismatch.self) { try await group.sync(1) }
        #expect(try group.devices[1].entries().map(\.title) == ["Mine"])
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: group.root.appending(path: "devices").path).count == 1)
    }
}

// MARK: - What sync and backup carry

/// Every stored field, by model: a new one belongs here, and says how it travels. One that does is compared after a sync
/// and after a restore.
@MainActor
@Suite(.serialized) struct CarriedFieldTests {
    private struct Field<Model> {
        let name: String
        let syncs: Bool
        let backsUp: Bool
        /// Nil for a field that stays on the device, or that every device makes for itself.
        let value: ((Model) -> String)?
    }

    private func carried<Model, Value>(
        _ name: String, _ path: KeyPath<Model, Value>, syncs: Bool = true, backsUp: Bool = true
    ) -> Field<Model> {
        Field(name: name, syncs: syncs, backsUp: backsUp) { Self.text($0[keyPath: path]) }
    }

    private func carried<Model>(_ name: String, _ value: @escaping (Model) -> String) -> Field<Model> {
        Field(name: name, syncs: true, backsUp: true, value: value)
    }

    private func local<Model>(_ name: String) -> Field<Model> {
        Field(name: name, syncs: false, backsUp: false, value: nil)
    }

    /// Descriptions of dates and data leave out what may differ.
    private static func text(_ value: Any) -> String {
        switch value {
        case let date as Date: "\(date.timeIntervalSinceReferenceDate)"
        case let data as Data: FileHashing.sha256(data: data)
        default: "\(value)"
        }
    }

    private var folderFields: [Field<Folder>] {
        [
            carried("id", \.id), carried("name", \.name), carried("createdAt", \.createdAt),
            carried("updatedAt", \.updatedAt), carried("sortOrder", \.sortOrder), carried("iconName", \.iconName),
            carried("version", \.version), carried("observedVersion", \.observedVersion),
            // The file has a name of its own on every device. A restore stores the picture anew, with another hash.
            local("coverImageName"), carried("coverHash", \.coverHash, backsUp: false),
            carried("awaitedCoverHash", \.awaitedCoverHash),
            carried("continuousPlayback", \.continuousPlayback),
            carried("continuousPlaybackUpdatedAt", \.continuousPlaybackUpdatedAt),
            carried("kind", \.kind), carried("credits", \.credits), carried("language", \.language),
            carried("folderDescription", \.folderDescription), carried("lastEntryID", \.lastEntryID),
            carried("lastEntryUpdatedAt", \.lastEntryUpdatedAt), carried("speechVoice", \.speechVoice),
            carried("speechSpeed", \.speechSpeed), carried("speechUpdatedAt", \.speechUpdatedAt),
            carried("bookDataHash", \.bookDataHash), carried("readingEntryID", \.readingEntryID),
            carried("readingOffset", \.readingOffset),
            carried("readingProjectionVersion", \.readingProjectionVersion),
            carried("readingTextHash", \.readingTextHash), carried("readingUpdatedAt", \.readingUpdatedAt),
            // Carried from the other side: `Entry.folder` and `BookManifest`.
            local("entries"), local("bookManifest"),
        ]
    }

    private var entryFields: [Field<Koro.Entry>] {
        [
            carried("id", \.id), carried("title", \.title), carried("body", \.body), carried("createdAt", \.createdAt),
            carried("updatedAt", \.updatedAt), carried("sortOrder", \.sortOrder),
            carried("lastPosition", \.lastPosition), carried("lastPositionUpdatedAt", \.lastPositionUpdatedAt),
            carried("lastPositionAudioHash", \.lastPositionAudioHash), carried("textOffset", \.textOffset),
            carried("textOffsetUpdatedAt", \.textOffsetUpdatedAt),
            carried("textOffsetProjectionVersion", \.textOffsetProjectionVersion),
            carried("textOffsetTextHash", \.textOffsetTextHash),
            // About the file on this device.
            local("audioFileURL"), local("localAudioState"),
            carried("audioHash", \.audioHash), carried("fileSize", \.fileSize),
            carried("audioOriginData", { Self.text($0.audioOrigin as Any) }),
            carried("audioSource", \.audioSource), carried("audioSourceUpdatedAt", \.audioSourceUpdatedAt),
            carried("version", \.version), carried("observedVersion", \.observedVersion),
            carried("bodyHash", \.bodyHash), carried("finishedAt", \.finishedAt),
            carried("finishedUpdatedAt", \.finishedUpdatedAt), carried("contentKind", \.contentKind),
            carried("documentHash", \.documentHash), carried("sourceRefs", \.sourceRefs),
            carried("renderedTextLength", \.renderedTextLength), carried("isPrimary", \.isPrimary),
            carried("projectionVersion", \.projectionVersion), carried("renderedTextHash", \.renderedTextHash),
            carried("tokensHash", \.tokensHash), carried("tokensProjectionVersion", \.tokensProjectionVersion),
            carried("tokensTextHash", \.tokensTextHash), carried("tokensAudioHash", \.tokensAudioHash),
            carried("deletedRecordings", \.deletedRecordings), carried("folder", \.folder?.id),
            // Carried as `EntryContent`.
            local("content"),
        ]
    }

    private var noteFields: [Field<Note>] {
        [
            carried("id", \.id), carried("entryId", \.entryId), carried("quote", \.quote),
            carried("comment", \.comment), carried("rangeLocation", \.rangeLocation),
            carried("rangeLength", \.rangeLength), carried("createdAt", \.createdAt),
            carried("updatedAt", \.updatedAt), carried("projectionVersion", \.projectionVersion),
            carried("renderedTextHash", \.renderedTextHash), carried("version", \.version),
            carried("observedVersion", \.observedVersion),
        ]
    }

    /// A backup holds what is in the library. Deletions are no part of it.
    private var tombstoneFields: [Field<Tombstone>] {
        [
            carried("id", \.id, backsUp: false), carried("entityType", \.entityType, backsUp: false),
            carried("deletedAt", \.deletedAt, backsUp: false), carried("version", \.version, backsUp: false),
        ]
    }

    private var contentFields: [Field<EntryContent>] {
        [carried("document", \.document), carried("tokens", \.tokens), local("entry")]
    }

    private var bookFields: [Field<BookManifest>] {
        func decoded<Value: Decodable>(_ type: Value.Type, _ data: Data?) -> String {
            Self.text(data.flatMap { try? JSONDecoder().decode(type, from: $0) } as Any)
        }
        return [
            carried("contents") { decoded([BookContentsItem].self, $0.contents) },
            carried("resources") { decoded([BookResourceRef].self, $0.resources) },
            carried("sourceFormat", \.sourceFormat), carried("sourceHash", \.sourceHash),
            carried("importerVersion", \.importerVersion),
            // The original stays where it was imported, and in backups made there.
            carried("sourceFileName", \.sourceFileName, syncs: false), local("folder"),
        ]
    }

    @Test func everyStoredFieldSaysHowItTravels() {
        let listed: [String: [String]] = [
            "Folder": folderFields.map(\.name), "Entry": entryFields.map(\.name), "Note": noteFields.map(\.name),
            "Tombstone": tombstoneFields.map(\.name), "EntryContent": contentFields.map(\.name),
            "BookManifest": bookFields.map(\.name),
        ]
        // The work of this device: nothing of it travels.
        let localModels: Set = ["AudioJob", "ChosenAudioFile"]
        let entities = Schema(LibrarySchema.models).entities
        #expect(Set(entities.map(\.name)) == localModels.union(listed.keys))
        for entity in entities where !localModels.contains(entity.name) {
            let stored = entity.storedProperties.map(\.name)
            #expect(listed[entity.name]?.sorted() == stored.sorted(), "\(entity.name)")
        }
    }

    /// A library in which every field that travels has a value of its own somewhere.
    private func filledLibrary() async throws -> Device {
        func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_790_000_000 + seconds) }
        func setVersion(_ record: some Versionable) { (record.version, record.observedVersion) = (3, 5) }
        let device = try Device()
        let book = try await device.importBook()
        let chapters = try device.entries()
        chapters[1].isPrimary = false
        book.credits = [Credit(name: "Ada", role: "author")]
        book.language = "de"
        book.folderDescription = "About"
        book.setSpeechSettings(voice: "bf_emma", speed: 1.25, now: date(1))
        book.setLastEntry(chapters[0].id, now: date(2))
        book.setReadingPlace(chapter: chapters[0], offset: 3, now: date(3))

        let covers = URL.documentsDirectory.appending(path: "Covers")
        try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
        let cover = device.track(covers.appending(path: "\(UUID().uuidString).jpg"))
        try Data("cover".utf8).write(to: cover)
        let folder = Folder(
            name: "Folder", createdAt: date(4), updatedAt: date(5), sortOrder: 7,
            coverImageName: cover.lastPathComponent, iconName: "star")
        folder.coverHash = FileHashing.sha256(string: "cover")
        folder.setContinuousPlayback(false, now: date(6))
        let waiting = Folder(name: "Waiting")
        waiting.awaitedCoverHash = FileHashing.sha256(string: "on its way")
        for folder in [folder, waiting] {
            setVersion(folder)
            device.context.insert(folder)
        }

        let entry = Entry(
            title: "Entry", body: "alpha *beta* gamma", createdAt: date(7), updatedAt: date(8), sortOrder: 9,
            folder: folder)
        let audio = device.track(URL.documentsDirectory.appending(path: "\(UUID().uuidString).m4a"))
        try Data("audio".utf8).write(to: audio)
        entry.audioFileURL = audio
        entry.fileSize = 5
        let hash = FileHashing.sha256(string: "audio")
        try entry.timeAudio(duration: 30, hash: hash)
        entry.audioOrigin = .userFile(name: "a.mp3")
        entry.mergeAudioSource(.userFile, updatedAt: date(10))
        entry.position = ReadingPosition(
            textOffset: 6, textOffsetUpdatedAt: date(11), seconds: 12, secondsUpdatedAt: date(11), audioHash: hash,
            textProjectionVersion: entry.textIdentity.version, textHash: entry.textIdentity.hash)
        entry.mergeFinished(at: date(12), updatedAt: date(13))
        entry.deletedRecordings = ["earlier"]
        setVersion(entry)
        device.context.insert(entry)

        let note = Note(
            entryId: entry.id, quote: "beta", comment: "Comment", range: NSRange(location: 6, length: 4),
            createdAt: date(14), updatedAt: date(15))
        (note.projectionVersion, note.renderedTextHash) = (entry.textIdentity.version, entry.textIdentity.hash)
        setVersion(note)
        device.context.insert(note)
        device.context.insert(Tombstone(id: UUID(), entityType: "note", deletedAt: date(16), version: 4))
        try device.context.save()
        return device
    }

    /// Compares the fields that `travels` names, record by record, and requires that they were set at all.
    private func compare<Model>(
        _ source: [Model], _ copy: [Model], blank: Model, _ fields: [Field<Model>], id: (Model) -> UUID?,
        _ travels: (Field<Model>) -> Bool
    ) throws {
        let copies = Dictionary(copy.map { (id($0), $0) }, uniquingKeysWith: { first, _ in first })
        for field in fields where travels(field) {
            let value = try #require(field.value)
            #expect(source.contains { value($0) != value(blank) }, "\(Model.self).\(field.name) is not tested")
            for record in source {
                let copy = try #require(copies[id(record)], "\(Model.self) did not come")
                #expect(value(copy) == value(record), "\(Model.self).\(field.name)")
            }
        }
    }

    private func compare(_ source: Device, _ copy: Device, isBackup: Bool) throws {
        func fetch<Model: PersistentModel>(_ device: Device, _: Model.Type) throws -> [Model] {
            try device.context.fetch(FetchDescriptor<Model>())
        }
        func travels<Model>(_ field: Field<Model>) -> Bool { isBackup ? field.backsUp : field.syncs }
        try compare(
            source.folders(), copy.folders(), blank: Folder(name: ""), folderFields, id: \.id, travels)
        try compare(
            source.entries(), copy.entries(), blank: Entry(title: "", body: ""), entryFields, id: \.id, travels)
        try compare(
            source.notes(), copy.notes(), blank: Note(entryId: UUID(), quote: "", range: NSRange()), noteFields,
            id: \.id, travels)
        try compare(
            source.tombstones(), copy.tombstones(), blank: Tombstone(id: UUID(), entityType: "", version: 0),
            tombstoneFields, id: \.id, travels)
        try compare(
            fetch(source, EntryContent.self), fetch(copy, EntryContent.self), blank: EntryContent(), contentFields,
            id: { $0.entry?.id }, travels)
        try compare(
            fetch(source, BookManifest.self), fetch(copy, BookManifest.self), blank: BookManifest(importerVersion: 0),
            bookFields, id: { $0.folder?.id }, travels)
    }

    private func removeFiles(of device: Device) throws {
        for entry in try device.entries() { AudioLibrary.removeAudio(from: entry) }
        for folder in try device.folders() {
            if let name = folder.coverImageName { CoverImageManager.shared.deleteImage(named: name) }
        }
        device.cleanUp()
    }

    @Test func aSyncBringsEveryFieldThatTravels() async throws {
        let (source, copy) = (try await filledLibrary(), try Device())
        try sync(from: source, to: copy)
        try compare(source, copy, isBackup: false)
        try removeFiles(of: copy)
        source.cleanUp()
    }

    @Test func aRestoreBringsEveryFieldThatIsBackedUp() async throws {
        let (source, copy) = (try await filledLibrary(), try Device())
        let archive = source.track(
            try await BackupManager.shared.createBackup(modelContext: source.context, books: source.storage))
        try await BackupManager.shared.restoreBackup(
            from: archive, modelContext: copy.context, books: copy.storage)
        try compare(source, copy, isBackup: true)
        try removeFiles(of: copy)
        source.cleanUp()
    }
}
