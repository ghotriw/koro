import Foundation
import Network
import SQLite3
import SwiftData
import Testing

@testable import Koro

@MainActor
private func library() throws -> ModelContext {
    ModelContext(
        try ModelContainer(
            for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
}

// MARK: - Word timings and the content model

@MainActor
@Test func wordTimingsLiveInTheEntrysContentModel() throws {
    let context = try library()
    let entry = Entry(title: "E", body: "one two")
    let timings = Data(#"[{"word":"one"}]"#.utf8)
    entry.tokens = timings
    context.insert(entry)
    try context.save()

    #expect(entry.content?.tokens == timings)
    #expect(entry.tokens == timings)
    #expect(entry.tokensHash == FileHashing.sha256(data: timings))
    #expect(try context.fetch(FetchDescriptor<EntryContent>()).count == 1)
}

@MainActor
@Test func clearingWordTimingsRemovesTheContentModelAndResetsTheHash() throws {
    let context = try library()
    let entry = Entry(title: "E", body: "one two")
    entry.tokens = Data("[]".utf8)
    context.insert(entry)
    try context.save()

    entry.tokens = nil
    try context.save()

    #expect(entry.content == nil)
    #expect(entry.tokensHash == FileHashing.emptyHash)
    #expect(try context.fetch(FetchDescriptor<EntryContent>()).isEmpty)
}

@MainActor
@Test func contentModelKeepsTheDocumentWhenWordTimingsAreCleared() throws {
    let context = try library()
    let entry = Entry(title: "E", body: "")
    entry.content = EntryContent(document: Data("doc".utf8), tokens: Data("[]".utf8))
    context.insert(entry)

    entry.tokens = nil

    #expect(entry.content?.document == Data("doc".utf8))
    #expect(entry.tokensHash == FileHashing.emptyHash)
}

@MainActor
@Test func deletingAFolderDeletesItsManifestEntriesAndTheirContent() throws {
    let context = try library()
    let folder = Folder(name: "Book")
    folder.bookManifest = BookManifest(importerVersion: 1)
    let entry = Entry(title: "E", body: "text", folder: folder)
    entry.tokens = Data("[]".utf8)
    context.insert(folder)
    context.insert(entry)
    try context.save()
    #expect(try context.fetch(FetchDescriptor<BookManifest>()).count == 1)
    #expect(try context.fetch(FetchDescriptor<EntryContent>()).count == 1)

    context.delete(folder)
    try context.save()

    #expect(try context.fetch(FetchDescriptor<Entry>()).isEmpty)
    #expect(try context.fetch(FetchDescriptor<BookManifest>()).isEmpty)
    #expect(try context.fetch(FetchDescriptor<EntryContent>()).isEmpty)
}

@Test func bookManifestStoresContentsAndResourcesAsJSON() throws {
    let chapter = UUID()
    let contents = [
        BookContentsItem(
            label: "Part I", children: [BookContentsItem(label: "Morning", entryID: chapter, anchor: "opening")])
    ]
    let resources = [BookResourceRef(id: "r1", mediaType: "image/png", hash: "abc")]

    let decodedContents = try JSONDecoder().decode(
        [BookContentsItem].self, from: JSONEncoder().encode(contents))
    let decodedResources = try JSONDecoder().decode(
        [BookResourceRef].self, from: JSONEncoder().encode(resources))

    #expect(decodedContents == contents)
    #expect(decodedResources == resources)
}

// MARK: - Sync manifest

@MainActor
@Test func syncManifestReportsTheStoredTokensHashWithoutHashingTheContent() throws {
    let context = try library()
    let withTimings = Entry(title: "With", body: "a")
    withTimings.tokens = Data("[1]".utf8)
    let without = Entry(title: "Without", body: "b")
    // Proves the manifest reads the stored hash: it cannot recompute one from this content.
    let stored = Entry(title: "Stored", body: "c")
    stored.tokens = Data("[2]".utf8)
    stored.tokensHash = "stored hash"
    [withTimings, without, stored].forEach { context.insert($0) }

    let manifest = try #require(SyncManifest.build(from: context))
    let hashes = Dictionary(uniqueKeysWithValues: manifest.entries.map { ($0.id, $0.tokensHash) })

    #expect(hashes[withTimings.id] == FileHashing.sha256(data: Data("[1]".utf8)))
    #expect(hashes[without.id] == FileHashing.emptyHash)
    #expect(hashes[stored.id] == "stored hash")
}

@MainActor
@Test func newScalarFieldsSurviveTheSyncManifestAndLandOnTheOtherDevice() throws {
    let source = try library()
    let folder = Folder(name: "Book")
    folder.kind = .book
    folder.credits = [Credit(name: "A. Author", role: "author")]
    folder.language = "fr"
    folder.folderDescription = "About"
    let resume = UUID()
    folder.setLastEntry(resume, now: Date(timeIntervalSince1970: 500))
    let entry = Entry(title: "Chapter", body: "text", folder: folder)
    entry.contentKind = .document
    let document = Data("a document".utf8)
    entry.documentHash = FileHashing.sha256(data: document)
    entry.content = EntryContent(document: document)
    entry.renderedTextLength = 4
    entry.isPrimary = false
    entry.projectionVersion = 1
    entry.renderedTextHash = "text hash"
    // An offset is kept only in the identity of the text it was made in.
    entry.textOffset = 2
    entry.textOffsetUpdatedAt = Date(timeIntervalSince1970: 400)
    entry.textOffsetProjectionVersion = 1
    entry.textOffsetTextHash = "text hash"
    entry.setTimings(Data("[]".utf8), projectionVersion: 1, textHash: "timings hash", audioHash: "timings audio")
    let note = Note(entryId: entry.id, quote: "te", range: NSRange(location: 0, length: 2))
    note.projectionVersion = 1
    note.renderedTextHash = "note hash"
    source.insert(folder)
    source.insert(entry)
    source.insert(note)
    try source.save()

    let wire = try JSONEncoder().encode(try #require(SyncManifest.build(from: source)))
    let manifest = try JSONDecoder().decode(SyncManifest.self, from: wire)
    let target = try library()
    let peer = UUID()
    SyncEngine.merge(remote: manifest, remotePeerUUID: peer, context: target, manager: P2PManager.shared)
    for (kind, data) in [("doc", document), ("tokens", Data("[]".utf8))] {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try data.write(to: url)
        SyncEngine.handleReceivedResource(
            name: "\(kind):\(entry.id.uuidString)", at: url, fromPeerUUID: peer, context: target,
            manager: P2PManager.shared)
    }

    let received = try #require(try target.fetch(FetchDescriptor<Folder>()).first)
    #expect(received.kind == .book)
    #expect(received.credits == [Credit(name: "A. Author", role: "author")])
    #expect(received.language == "fr")
    #expect(received.folderDescription == "About")
    #expect(received.lastEntryID == resume)
    #expect(received.lastEntryUpdatedAt == Date(timeIntervalSince1970: 500))

    let chapter = try #require(try target.fetch(FetchDescriptor<Entry>()).first)
    #expect(chapter.contentKind == .document)
    #expect(chapter.documentHash == FileHashing.sha256(data: document))
    #expect(chapter.content?.document == document)
    #expect(chapter.renderedTextLength == 4)
    #expect(chapter.isPrimary == false)
    #expect(chapter.projectionVersion == 1)
    #expect(chapter.renderedTextHash == "text hash")
    #expect(chapter.textOffset == 2)
    #expect(chapter.textOffsetTextHash == "text hash")
    #expect(chapter.tokensTextHash == "timings hash")
    #expect(chapter.tokensAudioHash == "timings audio")
    #expect(chapter.tokens == Data("[]".utf8))
    #expect(chapter.content?.tokens == Data("[]".utf8))

    let receivedNote = try #require(try target.fetch(FetchDescriptor<Note>()).first)
    #expect(receivedNote.projectionVersion == 1)
    #expect(receivedNote.renderedTextHash == "note hash")
}

// MARK: - Handshake versions

private func hello(
    protocolVersion: Int? = FormatVersions.syncProtocol, schema: Int? = FormatVersions.documentSchema,
    projection: Int? = FormatVersions.projection
) -> HelloPayload {
    HelloPayload(
        peerUUID: UUID(), displayName: "Peer", manifest: .empty, protocolVersion: protocolVersion,
        documentSchemaVersion: schema, projectionVersion: projection)
}

@Test func handshakeAcceptsAPeerWithEveryVersionEqual() {
    #expect(hello().versionMismatch == nil)
}

@Test func handshakeRefusesEachMismatchedVersionAndNamesTheFormat() throws {
    let protocolMismatch = try #require(hello(protocolVersion: FormatVersions.syncProtocol + 1).versionMismatch)
    #expect(protocolMismatch.format == "sync protocol")
    #expect(protocolMismatch.localizedDescription.contains("sync protocol"))

    let schemaMismatch = try #require(hello(schema: FormatVersions.documentSchema + 1).versionMismatch)
    #expect(schemaMismatch.format == "chapter document schema")
    #expect(schemaMismatch.localizedDescription.contains("chapter document schema"))

    let projectionMismatch = try #require(hello(projection: FormatVersions.projection + 1).versionMismatch)
    #expect(projectionMismatch.format == "text projection")
    #expect(projectionMismatch.localizedDescription.contains("text projection"))
}

@Test func handshakeRefusesAPeerThatDeclaresNoVersion() throws {
    #expect(hello(protocolVersion: nil).versionMismatch?.format == "sync protocol")
    #expect(hello(schema: nil).versionMismatch?.format == "chapter document schema")
    #expect(hello(projection: nil).versionMismatch?.format == "text projection")

    // A hello of a build before the versions existed.
    let old = try JSONEncoder().encode(hello())
    var object = try #require(try JSONSerialization.jsonObject(with: old) as? [String: Any])
    ["protocolVersion", "documentSchemaVersion", "projectionVersion"].forEach { object[$0] = nil }
    let decoded = try JSONDecoder().decode(HelloPayload.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(decoded.versionMismatch != nil)
}

@Test func handshakeVersionsSurviveTheWire() throws {
    let decoded = try JSONDecoder().decode(HelloPayload.self, from: JSONEncoder().encode(hello()))
    #expect(decoded.versionMismatch == nil)
}

@Test func syncFramesCarryTheRaisedProtocolVersion() {
    let frame = PeerConnection.makeFrameHeader(type: 0x01, headerLen: 0, dataLen: 1)
    #expect(frame[4] == UInt8(FormatVersions.syncProtocol))
    #expect(FormatVersions.syncProtocol >= 2)
}

// MARK: - Backup versions

@MainActor
@Test(arguments: [
    ("version", "backup format"),
    ("documentSchemaVersion", "chapter document schema"),
    ("projectionVersion", "text projection"),
])
func backupIsRefusedWholeForEachMismatchedVersion(key: String, format: String) async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appending(path: UUID().uuidString)
    try fm.createDirectory(at: dir.appending(path: "texts"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    try Data("body".utf8).write(to: dir.appending(path: "texts/e.txt"))
    var header = BackupManager.header
    header[key] = 99
    header["items"] = [
        ["type": "entry", "id": UUID().uuidString, "title": "T", "updatedAt": 10.0, "text_filename": "e.txt"]
    ]
    try JSONSerialization.data(withJSONObject: header).write(to: dir.appending(path: "manifest.json"))
    let archive = try zipArchive(of: dir)
    defer { try? fm.removeItem(at: archive) }

    let context = try library()
    let local = Entry(title: "Local", body: "local")
    context.insert(local)
    try context.save()

    let error = await #expect(throws: NSError.self) {
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: context)
    }
    #expect(error?.localizedDescription.contains(format) == true)
    let entries = try context.fetch(FetchDescriptor<Entry>())
    #expect(entries.map(\.title) == ["Local"])
}

@MainActor
@Test func backupOfThePreviousBuildIsRefusedWithAMessage() async throws {
    // Version 1 and no document schema or projection.
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appending(path: UUID().uuidString)
    try fm.createDirectory(at: dir.appending(path: "texts"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    try JSONSerialization.data(withJSONObject: ["version": 1, "items": [[String: Any]]()])
        .write(to: dir.appending(path: "manifest.json"))
    let archive = try zipArchive(of: dir)
    defer { try? fm.removeItem(at: archive) }

    let context = try library()
    let error = await #expect(throws: NSError.self) {
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: context)
    }
    #expect(error?.localizedDescription.contains("backup format") == true)
}

@Test func backupDeclaresEveryFormatItDependsOn() {
    let header = BackupManager.header
    #expect(header["version"] as? Int == FormatVersions.backupFormat)
    #expect(header["documentSchemaVersion"] as? Int == FormatVersions.documentSchema)
    #expect(header["projectionVersion"] as? Int == FormatVersions.projection)
    #expect(FormatVersions.backupFormat >= 2)
}

@MainActor
@Test func newFieldsAndWordTimingsSurviveABackupRoundTrip() async throws {
    let source = try library()
    let folder = Folder(name: "Book")
    folder.kind = .book
    folder.credits = [Credit(name: "Ada", role: "author"), Credit(name: "Bo", role: "editor")]
    folder.language = "de"
    folder.folderDescription = "Описание"
    let resume = UUID()
    folder.setLastEntry(resume, now: Date(timeIntervalSince1970: 700))
    let entry = Entry(title: "Глава", body: "Ünï text", folder: folder)
    entry.contentKind = .none
    entry.documentHash = "doc"
    entry.renderedTextLength = 8
    entry.isPrimary = false
    entry.projectionVersion = 1
    entry.renderedTextHash = "rt"
    entry.textOffsetProjectionVersion = 1
    entry.textOffsetTextHash = "rt"
    let timings = Data(#"[{"word":"Ünï"}]"#.utf8)
    entry.setTimings(timings, projectionVersion: 1, textHash: "tt", audioHash: "ta")
    entry.textOffset = 2
    entry.textOffsetUpdatedAt = Date(timeIntervalSince1970: 800)
    let note = Note(entryId: entry.id, quote: "Ünï", range: NSRange(location: 0, length: 3))
    note.projectionVersion = 1
    note.renderedTextHash = "nh"
    source.insert(folder)
    source.insert(entry)
    source.insert(note)
    try source.save()

    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    defer { try? FileManager.default.removeItem(at: archive) }
    let restored = try library()
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: restored)

    let restoredFolder = try #require(try restored.fetch(FetchDescriptor<Folder>()).first)
    #expect(restoredFolder.kind == .book)
    #expect(restoredFolder.credits == folder.credits)
    #expect(restoredFolder.language == "de")
    #expect(restoredFolder.folderDescription == "Описание")
    #expect(restoredFolder.lastEntryID == resume)
    #expect(restoredFolder.lastEntryUpdatedAt == Date(timeIntervalSince1970: 700))

    let restoredEntry = try #require(try restored.fetch(FetchDescriptor<Entry>()).first)
    #expect(restoredEntry.contentKind == .none)
    #expect(restoredEntry.documentHash == "doc")
    #expect(restoredEntry.renderedTextLength == 8)
    #expect(restoredEntry.isPrimary == false)
    #expect(restoredEntry.projectionVersion == 1)
    #expect(restoredEntry.renderedTextHash == "rt")
    #expect(restoredEntry.textOffsetProjectionVersion == 1)
    #expect(restoredEntry.textOffsetTextHash == "rt")
    #expect(restoredEntry.tokensProjectionVersion == 1)
    #expect(restoredEntry.tokensTextHash == "tt")
    #expect(restoredEntry.tokensAudioHash == "ta")
    #expect(restoredEntry.tokens == timings)
    #expect(restoredEntry.content?.tokens == timings)
    #expect(restoredEntry.tokensHash == FileHashing.sha256(data: timings))

    let restoredNote = try #require(try restored.fetch(FetchDescriptor<Note>()).first)
    #expect(restoredNote.projectionVersion == 1)
    #expect(restoredNote.renderedTextHash == "nh")
}

// MARK: - Store recreation

@Test func storePlanOpensCurrentStoresAndAsksBeforeRecreatingOthers() {
    #expect(StoreLaunchPlan.plan(storeExists: true, recordedFormat: 1, currentFormat: 1) == .open)
    #expect(StoreLaunchPlan.plan(storeExists: false, recordedFormat: 1, currentFormat: 1) == .open)
    #expect(
        StoreLaunchPlan.plan(storeExists: true, recordedFormat: nil, currentFormat: 1, layout: .other)
            == .askBeforeRecreating)
    #expect(StoreLaunchPlan.plan(storeExists: true, recordedFormat: 1, currentFormat: 2) == .askBeforeRecreating)
    #expect(StoreLaunchPlan.plan(storeExists: false, recordedFormat: nil, currentFormat: 1) == .createFresh)
    // The record is trusted unless the format's tables are gone; an unreadable file is opened and its error shown.
    #expect(
        StoreLaunchPlan.plan(storeExists: true, recordedFormat: 1, currentFormat: 1, layout: .other)
            == .askBeforeRecreating)
    #expect(StoreLaunchPlan.plan(storeExists: true, recordedFormat: 1, currentFormat: 1, layout: .unreadable) == .open)
    #expect(
        StoreLaunchPlan.plan(storeExists: true, recordedFormat: nil, currentFormat: 1, layout: .unreadable)
            == .askBeforeRecreating)
}

/// Library files inside the store's own temporary directory. A test never gets the real Documents or Books
/// directories: recreation deletes the files in them.
private func isolatedFiles(next url: URL) -> LibraryFiles {
    let root = url.deletingLastPathComponent()
    return LibraryFiles(documents: root.appending(path: "Documents"), books: root.appending(path: "Books"))
}

private func temporaryStoreURL() -> URL {
    URL.temporaryDirectory.appending(path: "store-\(UUID().uuidString)").appending(path: "default.store")
}

@MainActor
@Test func storeOfAnotherFormatIsKeptUntilTheUserConfirmsRecreation() throws {
    let url = temporaryStoreURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    let previous = LibraryStore(url: url, format: 1, files: isolatedFiles(next: url))
    #expect(previous.plan == .createFresh)
    do {
        let container = try previous.open()
        container.mainContext.insert(Folder(name: "Old library"))
        try container.mainContext.save()
    }
    #expect(previous.plan == .open)

    let next = LibraryStore(url: url, format: 2, files: isolatedFiles(next: url))
    #expect(next.plan == .askBeforeRecreating)
    // Planning and opening change nothing.
    var old: ModelContainer? = try next.open()
    #expect(try old?.mainContext.fetch(FetchDescriptor<Folder>()).map(\.name) == ["Old library"])
    #expect(next.plan == .askBeforeRecreating)
    old = nil

    let fresh = try next.recreate()
    #expect(try fresh.mainContext.fetch(FetchDescriptor<Folder>()).isEmpty)
    #expect(next.recordedFormat == 2)
    #expect(next.plan == .open)
}

@MainActor
@Test func storeThatFailsToOpenIsReportedAndNeverDeleted() throws {
    let url = temporaryStoreURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let store = LibraryStore(url: url, format: 1, files: isolatedFiles(next: url))
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let garbage = Data("not a database".utf8)
    try garbage.write(to: url)
    try Data("1\n".utf8).write(to: url.deletingLastPathComponent().appending(path: "koro-store-format"))
    #expect(store.plan == .open)

    #expect(throws: (any Error).self) { try store.open() }

    #expect(try Data(contentsOf: url) == garbage)
    #expect(store.recordedFormat == 1)
}

// MARK: - Identity travels with the value it describes

@MainActor
private func twoCopies(of id: UUID) throws -> (
    remote: Entry, remoteContext: ModelContext, local: Entry, localContext: ModelContext
) {
    func make(version: Int64) throws -> (Entry, ModelContext) {
        let context = try library()
        let entry = Entry(id: id, title: "E", body: "text", updatedAt: Date(timeIntervalSince1970: 100))
        entry.bodyHash = FileHashing.sha256(string: "text")
        entry.version = version
        context.insert(entry)
        try context.save()
        return (entry, context)
    }
    let remote = try make(version: 5)
    let local = try make(version: 1)
    return (remote.0, remote.1, local.0, local.1)
}

@MainActor
private func mergeManifest(of remote: ModelContext, into local: ModelContext) throws {
    let wire = try JSONEncoder().encode(try #require(SyncManifest.build(from: remote)))
    let manifest = try JSONDecoder().decode(SyncManifest.self, from: wire)
    SyncEngine.merge(remote: manifest, remotePeerUUID: UUID(), context: local, manager: P2PManager.shared)
}

@MainActor
@Test func newerRecordKeepsTheLocalTextPositionAndItsIdentity() throws {
    let copies = try twoCopies(of: UUID())
    // The peer renamed the entry (higher version); its position is older than ours.
    copies.remote.title = "Renamed"
    copies.remote.textOffset = 3
    copies.remote.textOffsetUpdatedAt = Date(timeIntervalSince1970: 10)
    copies.remote.textOffsetProjectionVersion = 1
    copies.remote.textOffsetTextHash = "remote text"
    copies.local.textOffset = 7
    copies.local.textOffsetUpdatedAt = Date(timeIntervalSince1970: 20)
    copies.local.textOffsetProjectionVersion = 1
    copies.local.textOffsetTextHash = "local text"

    try mergeManifest(of: copies.remoteContext, into: copies.localContext)

    #expect(copies.local.title == "Renamed")
    #expect(copies.local.textOffset == 7)
    #expect(copies.local.textOffsetTextHash == "local text")
}

@MainActor
@Test func newerPeerTextPositionBringsItsIdentity() throws {
    let copies = try twoCopies(of: UUID())
    copies.remote.textOffset = 9
    copies.remote.textOffsetUpdatedAt = Date(timeIntervalSince1970: 30)
    // The peer made it in the text both copies hold.
    let identity = copies.local.textIdentity
    copies.remote.textOffsetProjectionVersion = identity.version
    copies.remote.textOffsetTextHash = identity.hash
    copies.local.textOffset = 7
    copies.local.textOffsetUpdatedAt = Date(timeIntervalSince1970: 20)
    copies.local.textOffsetProjectionVersion = 1
    copies.local.textOffsetTextHash = "local text"

    try mergeManifest(of: copies.remoteContext, into: copies.localContext)

    #expect(copies.local.textOffset == 9)
    #expect(copies.local.textOffsetTextHash == identity.hash)
}

@MainActor
@Test func newerPeerTextPositionOfAnotherIdentityIsNotTaken() throws {
    let copies = try twoCopies(of: UUID())
    copies.remote.textOffset = 9
    copies.remote.textOffsetUpdatedAt = Date(timeIntervalSince1970: 30)
    copies.remote.textOffsetProjectionVersion = 1
    copies.remote.textOffsetTextHash = "another text"
    copies.local.textOffset = 2
    copies.local.textOffsetUpdatedAt = Date(timeIntervalSince1970: 20)
    copies.local.textOffsetProjectionVersion = copies.local.textIdentity.version
    copies.local.textOffsetTextHash = copies.local.textIdentity.hash

    try mergeManifest(of: copies.remoteContext, into: copies.localContext)

    #expect(copies.local.textOffset == 2)
    #expect(copies.local.textOffsetTextHash == copies.local.textIdentity.hash)
}

@MainActor
@Test func timingsAreNamedAnewOnlyForTheTextAndAudioThatAreHere() throws {
    let copies = try twoCopies(of: UUID())
    let data = Data("[]".utf8)
    let text = copies.local.textIdentity
    for copy in [copies.local, copies.remote] { copy.audioHash = "audio" }
    copies.local.setTimings(data, projectionVersion: 1, textHash: "old text", audioHash: "audio")
    // The peer's timings name a text that has not arrived here.
    copies.remote.setTimings(data, projectionVersion: 1, textHash: "new text", audioHash: "audio")
    copies.remote.version += 1
    try mergeManifest(of: copies.remoteContext, into: copies.localContext)
    #expect(copies.local.tokensTextHash == "old text")

    copies.remote.setTimings(data, projectionVersion: text.version, textHash: text.hash, audioHash: "audio")
    copies.remote.version += 1
    try mergeManifest(of: copies.remoteContext, into: copies.localContext)
    #expect(copies.local.tokensTextHash == text.hash)
    #expect(copies.local.tokensAudioHash == "audio")
}

@MainActor
@Test func peerWithAnUnknownIdentityDoesNotReplaceAKnownOne() throws {
    let copies = try twoCopies(of: UUID())
    let data = Data("[]".utf8)
    copies.local.setTimings(data, projectionVersion: 1, textHash: "text", audioHash: "audio")
    copies.remote.setTimings(data, projectionVersion: 1, textHash: "other", audioHash: nil)
    copies.remote.version += 1

    try mergeManifest(of: copies.remoteContext, into: copies.localContext)

    #expect(copies.local.tokensTextHash == "text")
    #expect(copies.local.tokensAudioHash == "audio")
}

@MainActor
@Test func timingsKeepTheirIdentityWhenOnlyTheRecordIsNewer() throws {
    let copies = try twoCopies(of: UUID())
    let timings = Data("[]".utf8)
    copies.remote.setTimings(timings, projectionVersion: 1, textHash: "remote timings")
    copies.local.setTimings(timings, projectionVersion: 1, textHash: "local timings")
    copies.remote.title = "Renamed"

    try mergeManifest(of: copies.remoteContext, into: copies.localContext)

    #expect(copies.local.title == "Renamed")
    #expect(copies.local.tokens == timings)
    #expect(copies.local.tokensTextHash == "local timings")
}

@MainActor
@Test func settingTheSameTimingsAgainKeepsTheirIdentityAndNewOnesLoseIt() throws {
    let entry = Entry(title: "E", body: "t")
    entry.setTimings(Data("[1]".utf8), projectionVersion: 1, textHash: "h")

    entry.tokens = Data("[1]".utf8)
    #expect(entry.tokensTextHash == "h")

    entry.tokens = Data("[2]".utf8)
    #expect(entry.tokensTextHash == nil)
    #expect(entry.tokensProjectionVersion == nil)
}

@MainActor
@Test func backupWithoutTimingsLeavesTheLocalTimingsAndTheirIdentity() async throws {
    let id = UUID()
    let source = try library()
    let archived = Entry(id: id, title: "Archived", body: "text", updatedAt: Date(timeIntervalSince1970: 500))
    archived.tokensTextHash = "stray identity"  // identity without timings is not written
    source.insert(archived)
    try source.save()
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    defer { try? FileManager.default.removeItem(at: archive) }

    let local = try library()
    let existing = Entry(id: id, title: "Local", body: "text", updatedAt: Date(timeIntervalSince1970: 100))
    let timings = Data("[3]".utf8)
    existing.setTimings(timings, projectionVersion: 1, textHash: "local timings")
    local.insert(existing)
    try local.save()

    try await BackupManager.shared.restoreBackup(from: archive, modelContext: local)

    #expect(existing.title == "Archived")
    #expect(existing.tokens == timings)
    #expect(existing.tokensTextHash == "local timings")
    #expect(existing.tokensProjectionVersion == 1)
}

@MainActor
@Test func restoredTextPositionBringsItsIdentity() async throws {
    let source = try library()
    let entry = Entry(title: "E", body: "text")
    entry.textOffset = 2
    entry.textOffsetUpdatedAt = Date(timeIntervalSince1970: 800)
    entry.textOffsetProjectionVersion = entry.textIdentity.version
    entry.textOffsetTextHash = entry.textIdentity.hash
    source.insert(entry)
    try source.save()
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    defer { try? FileManager.default.removeItem(at: archive) }

    let restored = try library()
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: restored)

    let result = try #require(try restored.fetch(FetchDescriptor<Entry>()).first)
    #expect(result.textOffset == 2)
    #expect(result.textOffsetProjectionVersion == result.textIdentity.version)
    #expect(result.textOffsetTextHash == result.textIdentity.hash)
}

// MARK: - Store record order

@MainActor
@Test func currentStoreThatLostItsFormatRecordIsOpenedNotRecreated() throws {
    let url = temporaryStoreURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let store = LibraryStore(url: url, format: 1, files: isolatedFiles(next: url))
    do {
        let container = try store.open()
        container.mainContext.insert(Folder(name: "Kept"))
        try container.mainContext.save()
    }
    try FileManager.default.removeItem(at: url.deletingLastPathComponent().appending(path: "koro-store-format"))
    #expect(store.recordedFormat == nil)

    #expect(store.plan == .open)
    let reopened = try store.open()

    #expect(try reopened.mainContext.fetch(FetchDescriptor<Folder>()).map(\.name) == ["Kept"])
    #expect(store.recordedFormat == 1)
}

@Test func storeOfAnOldLayoutWithoutARecordStillAsksFirst() throws {
    let url = temporaryStoreURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    var db: OpaquePointer?
    #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
    #expect(sqlite3_exec(db, "CREATE TABLE ZENTRY (Z_PK INTEGER PRIMARY KEY)", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)

    #expect(LibraryStore(url: url, format: 1, files: isolatedFiles(next: url)).plan == .askBeforeRecreating)
}

@Test func storeWithAnUnreadableFileAndNoRecordAsksFirst() throws {
    let url = temporaryStoreURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("garbage".utf8).write(to: url)

    #expect(LibraryStore(url: url, format: 1, files: isolatedFiles(next: url)).plan == .askBeforeRecreating)
    #expect(FileManager.default.fileExists(atPath: url.path))
}

@MainActor
@Test func formatIsRecordedBeforeANewStoreIsCreated() throws {
    let url = temporaryStoreURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    // The record cannot be written: a directory sits where the file belongs.
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent().appending(path: "koro-store-format"), withIntermediateDirectories: true)

    #expect(throws: (any Error).self) { try LibraryStore(url: url, format: 1, files: isolatedFiles(next: url)).open() }

    // No store exists without its record, so the next launch cannot take it for another format.
    #expect(!FileManager.default.fileExists(atPath: url.path))
}

@MainActor
@Test func storeThatLostItsTablesDespiteTheRecordAsksBeforeRecreating() throws {
    let url = temporaryStoreURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    // An older build migrated the store to its own schema: no EntryContent or BookManifest.
    var db: OpaquePointer?
    #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
    #expect(sqlite3_exec(db, "CREATE TABLE ZENTRY (Z_PK INTEGER PRIMARY KEY)", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)
    try Data("1\n".utf8).write(to: url.deletingLastPathComponent().appending(path: "koro-store-format"))
    let store = LibraryStore(url: url, format: 1, files: isolatedFiles(next: url))

    #expect(store.layout == .other)
    #expect(store.plan == .askBeforeRecreating)
    #expect(FileManager.default.fileExists(atPath: url.path))
}

/// Everything here lives under a temporary directory: recreation deletes files, so no test may use the real ones.
@MainActor
@Test func recreationDeletesTheLibrarysFilesAndLeavesModelsAndOtherFiles() throws {
    let root = URL.temporaryDirectory.appending(path: "library-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let fm = FileManager.default
    let documents = root.appending(path: "Documents")
    let support = root.appending(path: "Support")
    try fm.createDirectory(at: documents.appending(path: "Covers"), withIntermediateDirectories: true)
    try fm.createDirectory(at: support.appending(path: "Books/folder"), withIntermediateDirectories: true)
    try fm.createDirectory(at: support.appending(path: "Koro/Models"), withIntermediateDirectories: true)
    for path in ["Documents/a.m4a", "Documents/b.mp3", "Documents/Covers/c.jpg", "Support/Books/folder/r.png"] {
        try Data("x".utf8).write(to: root.appending(path: path))
    }
    try Data("keep".utf8).write(to: documents.appending(path: "notes.txt"))
    try Data("keep".utf8).write(to: support.appending(path: "Koro/Models/model.bin"))
    let url = support.appending(path: "default.store")
    let store = LibraryStore(
        url: url, format: 1, files: LibraryFiles(documents: documents, books: support.appending(path: "Books")))
    var old: ModelContainer? = try store.open()
    old?.mainContext.insert(Folder(name: "Old"))
    try old?.mainContext.save()
    old = nil

    let fresh = try store.recreate()

    #expect(try fresh.mainContext.fetch(FetchDescriptor<Folder>()).isEmpty)
    #expect(!fm.fileExists(atPath: documents.appending(path: "a.m4a").path))
    #expect(!fm.fileExists(atPath: documents.appending(path: "b.mp3").path))
    #expect(!fm.fileExists(atPath: documents.appending(path: "Covers").path))
    #expect(!fm.fileExists(atPath: support.appending(path: "Books").path))
    #expect(fm.fileExists(atPath: documents.appending(path: "notes.txt").path))
    #expect(fm.fileExists(atPath: support.appending(path: "Koro/Models/model.bin").path))
}

@MainActor
@Test func failureToOpenLeavesTheLibrarysFilesAlone() throws {
    let root = URL.temporaryDirectory.appending(path: "library-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let audio = root.appending(path: "a.m4a")
    try Data("x".utf8).write(to: audio)
    let url = root.appending(path: "default.store")
    try Data("not a database".utf8).write(to: url)
    try Data("1\n".utf8).write(to: root.appending(path: "koro-store-format"))
    let store = LibraryStore(
        url: url, format: 1, files: LibraryFiles(documents: root, books: root.appending(path: "Books")))

    #expect(throws: (any Error).self) { try store.open() }

    #expect(FileManager.default.fileExists(atPath: audio.path))
    #expect(FileManager.default.fileExists(atPath: url.path))
}

// MARK: - Notes re-anchored in a new text

@MainActor
@Test func reanchoredNoteTakesTheEntrysCurrentTextIdentity() throws {
    let context = try library()
    let entry = Entry(title: "E", body: "intro. target here")
    let note = Note(entryId: entry.id, quote: "target", range: NSRange(location: 0, length: 6))
    note.projectionVersion = 1
    note.renderedTextHash = "H1"
    context.insert(entry)
    context.insert(note)

    NoteAnchoring.reanchorNotes(of: entry, in: context)

    #expect(note.rangeLocation == 7)
    #expect(note.renderedTextHash == entry.textIdentity.hash)
}

@MainActor
@Test func reanchoredNoteTakesTheIdentityTheProjectionComputes() throws {
    let context = try library()
    let entry = Entry(title: "E", body: "intro. target here")
    let note = Note(entryId: entry.id, quote: "target", range: NSRange(location: 0, length: 6))
    note.projectionVersion = 1
    note.renderedTextHash = "H1"
    context.insert(entry)
    context.insert(note)

    NoteAnchoring.reanchorNotes(of: entry, in: context)

    #expect(note.rangeLocation == 7)
    #expect(note.textIdentity == entry.projection.identity)
}

@MainActor
@Test func noteVerifiedAtItsRangeTakesTheEntrysIdentity() throws {
    let context = try library()
    let entry = Entry(title: "E", body: "intro. target here")
    let note = Note(entryId: entry.id, quote: "target", range: NSRange(location: 7, length: 6))
    note.projectionVersion = 1
    note.renderedTextHash = "H1"
    context.insert(entry)
    context.insert(note)

    NoteAnchoring.reanchorNotes(of: entry, in: context)

    #expect(note.rangeLocation == 7)
    #expect(note.textIdentity == entry.textIdentity)
}

@MainActor
@Test func noteMadeInTheEntrysIdentityIsLeftAlone() throws {
    let context = try library()
    let entry = Entry(title: "E", body: "intro. target here")
    let note = Note(entryId: entry.id, quote: "target", range: NSRange(location: 7, length: 6))
    note.projectionVersion = entry.projection.identity.version
    note.renderedTextHash = entry.projection.identity.hash
    let version = note.version
    context.insert(entry)
    context.insert(note)

    NoteAnchoring.reanchorNotes(of: entry, in: context)

    #expect(note.version == version)
    #expect(note.range == NSRange(location: 7, length: 6))
}

// MARK: - Refused peers

@MainActor
@Test func refusedPeerIsNotDialedAgainAndTheMessageNamesTheFormat() {
    let manager = P2PManager.shared
    let peer = UUID()
    defer { manager.stop() }

    manager.refuse(
        peer: "Phone", peerID: peer,
        mismatch: FormatVersions.Mismatch(format: "text projection", ours: 1, theirs: 2))

    #expect(manager.refusedPeerIDs.contains(peer))
    #expect(manager.refusals[peer.uuidString]?.contains("text projection") == true)
}

@MainActor
@Test func aCompatiblePeerConnectingKeepsAnotherPeersRefusalAndStoppingSyncClearsThem() {
    let manager = P2PManager.shared
    let refused = UUID()
    let other = UUID()
    defer {
        manager.activeConnections.removeValue(forKey: other)
        manager.peers.removeAll { $0.id == other }
        manager.stop()
    }
    manager.refuse(
        peer: "Phone", peerID: refused, mismatch: FormatVersions.Mismatch(format: "sync protocol", ours: 2, theirs: 3))
    manager.refuse(
        peer: "Tablet", peerID: other, mismatch: FormatVersions.Mismatch(format: "sync protocol", ours: 2, theirs: 3))
    let connection = PeerConnection(
        connection: NWConnection(host: "127.0.0.1", port: 9, using: .tcp), displayName: "Tablet", isOutbound: false,
        manager: manager)
    let hello = HelloPayload(
        peerUUID: other, displayName: "Tablet", manifest: .empty, protocolVersion: FormatVersions.syncProtocol,
        documentSchemaVersion: FormatVersions.documentSchema, projectionVersion: FormatVersions.projection)

    manager.handlePeerHello(hello: hello, connection: connection)

    #expect(manager.refusals[other.uuidString] == nil)
    #expect(manager.refusals[refused.uuidString] != nil)

    manager.stop()
    #expect(manager.refusals.isEmpty)
    #expect(manager.refusedPeerIDs.isEmpty)
}

// MARK: - A peer that closes without answering

@Test(arguments: [
    // retry, outbound, helloReceived, refused, helloSent → outcome
    (true, true, false, false, true, PeerConnection.EndOutcome.unanswered),
    (true, true, false, false, false, .retryOtherEndpoint),
    (true, true, true, false, true, .none),
    (true, true, false, true, true, .none),
    (false, true, false, false, true, .none),
    (true, false, false, false, true, .none),
])
func endOfAnOutboundConnectionIsJudgedByWhatWasExchanged(
    retry: Bool, outbound: Bool, received: Bool, refused: Bool, sent: Bool, expected: PeerConnection.EndOutcome
) {
    #expect(
        PeerConnection.endOutcome(
            retry: retry, isOutbound: outbound, helloReceived: received, refused: refused, helloSent: sent)
            == expected)
}

@MainActor
@Test func peerThatKeepsClosingAfterOurHelloIsGivenUpWithoutClaimingAVersionUntilItComesBack() {
    let manager = P2PManager.shared
    let peer = UUID()
    defer { manager.stop() }

    func end() {
        manager.connectionEnded(
            .unanswered, peerName: "iPhone", peerID: peer, endpoint: .hostPort(host: "127.0.0.1", port: 9))
    }
    // A dropped connection or two is no refusal.
    for _ in 1..<P2PManager.unansweredLimit { end() }
    #expect(manager.refusals.isEmpty)
    end()

    #expect(manager.unansweredAttempts[peer] == P2PManager.unansweredLimit)
    #expect(!manager.refusedPeerIDs.contains(peer))
    let message = manager.refusals[peer.uuidString] ?? ""
    #expect(message.contains("iPhone did not answer"))
    #expect(!message.contains("version 1") && !message.contains("version 2"))
    #expect(manager.failedEndpoints[peer] == nil)

    manager.forgetUnansweredPeers(notIn: [peer])
    #expect(manager.unansweredAttempts[peer] != nil)
    manager.forgetUnansweredPeers(notIn: [])
    #expect(manager.unansweredAttempts.isEmpty && manager.refusals.isEmpty)
}

@MainActor
@Test func connectionThatEndedBeforeOurHelloIsRetriedElsewhereAsBefore() {
    let manager = P2PManager.shared
    let peer = UUID()
    let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 9)
    defer { manager.stop() }

    manager.connectionEnded(.retryOtherEndpoint, peerName: "iPhone", peerID: peer, endpoint: endpoint)

    #expect(manager.failedEndpoints[peer]?.contains(endpoint) == true)
    #expect(!manager.refusedPeerIDs.contains(peer))
    #expect(manager.refusals.isEmpty)
}

@MainActor
@Test func connectionThatEndedAfterTheirHelloIsNeitherRefusedNorRetried() {
    let manager = P2PManager.shared
    let peer = UUID()
    defer { manager.stop() }

    manager.connectionEnded(
        .none, peerName: "iPhone", peerID: peer, endpoint: .hostPort(host: "127.0.0.1", port: 9))

    #expect(manager.refusals.isEmpty)
    #expect(manager.refusedPeerIDs.isEmpty)
    #expect(manager.failedEndpoints[peer] == nil)
}

@MainActor
@Test func stoppingSyncForgetsAnUnansweredPeer() {
    let manager = P2PManager.shared
    let peer = UUID()
    for _ in 0..<P2PManager.unansweredLimit { manager.helloUnanswered(by: "iPhone", peerID: peer) }
    #expect(!manager.refusals.isEmpty)

    manager.stop()

    #expect(manager.refusals.isEmpty)
    #expect(manager.unansweredAttempts.isEmpty)
}
