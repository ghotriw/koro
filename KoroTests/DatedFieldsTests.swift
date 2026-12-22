import Foundation
import SwiftData
import Testing

@testable import Koro

private let earlier = Date(timeIntervalSince1970: 1_700_000_000)
private let later = Date(timeIntervalSince1970: 1_800_000_000)
private let edited = Date(timeIntervalSince1970: 1_600_000_000)

/// SyncEngine keeps its pending state in statics, so these run one at a time.
@MainActor
@Suite(.serialized) struct DatedFieldsSyncTests {
    @Test func newerRemoteValuesAreTaken() throws {
        let local = try Library(continuous: false, finishedAt: earlier, updatedAt: earlier)
        let remote = try Library(continuous: true, finishedAt: later, updatedAt: later, sharing: local)

        try local.merge(remote.manifest())

        local.expect(continuous: true, finishedAt: later, updatedAt: later)
    }

    @Test func olderRemoteValuesAreIgnored() throws {
        let local = try Library(continuous: true, finishedAt: later, updatedAt: later)
        let remote = try Library(continuous: false, finishedAt: earlier, updatedAt: earlier, sharing: local)

        try local.merge(remote.manifest())

        local.expect(continuous: true, finishedAt: later, updatedAt: later)
    }

    @Test func newerClearedValuesAreTaken() throws {
        let local = try Library(continuous: true, finishedAt: earlier, updatedAt: earlier)
        let remote = try Library(continuous: false, finishedAt: nil, updatedAt: later, sharing: local)

        try local.merge(remote.manifest())

        local.expect(continuous: false, finishedAt: nil, updatedAt: later)
    }

    /// The record with the higher version loses on the dated fields when its dates are older, and the
    /// other way round. Merging them does not bump the version.
    @Test(arguments: [true, false])
    func datesDecideWhateverTheVersions(remoteRecordIsNewer: Bool) throws {
        let local = try Library(continuous: false, finishedAt: earlier, updatedAt: earlier)
        let remote = try Library(continuous: true, finishedAt: later, updatedAt: later, sharing: local)
        // Newer values on the side with the older record, and the reverse.
        let (older, newer) = remoteRecordIsNewer ? (remote, local) : (local, remote)
        newer.folder.version = 2
        newer.entry.version = 2
        older.folder.version = 1
        older.entry.version = 1

        try local.merge(remote.manifest())

        local.expect(continuous: true, finishedAt: later, updatedAt: later)
        #expect(local.folder.version == 2)
        #expect(local.entry.version == 2)

        // And back: the older dates do not return.
        try local.merge(Library(continuous: false, finishedAt: nil, updatedAt: earlier, sharing: local).manifest())
        local.expect(continuous: true, finishedAt: later, updatedAt: later)
        #expect(local.folder.version == 2)
        #expect(local.entry.version == 2)
    }

    @Test func insertedRecordsCopyValuesAndDates() throws {
        let remote = try Library(continuous: true, finishedAt: earlier, updatedAt: later)
        let context = try emptyContext()
        let peer = UUID()

        SyncEngine.merge(
            remote: try remote.manifest(), remotePeerUUID: peer, context: context, manager: P2PManager.shared)
        let body = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try Data(remote.entry.body.utf8).write(to: body)
        SyncEngine.handleReceivedResource(
            name: "body:\(remote.entry.id.uuidString)", at: body, fromPeerUUID: peer, context: context,
            manager: P2PManager.shared)

        let folder = try #require(try context.fetch(FetchDescriptor<Folder>()).first)
        let entry = try #require(try context.fetch(FetchDescriptor<Entry>()).first)
        #expect(folder.continuousPlayback == true)
        #expect(folder.continuousPlaybackUpdatedAt == later)
        #expect(entry.finishedAt == earlier)
        #expect(entry.finishedUpdatedAt == later)
    }

    /// The peer's audio can change after it sent its manifest; its timings would then belong to other audio.
    @Test(arguments: [true, false])
    func aNewEntryTakesOnlyTheAudioItsRecordNames(isNamed: Bool) throws {
        let remote = try Library(continuous: true, finishedAt: nil, updatedAt: nil)
        try remote.entry.timeAudio(hash: FileHashing.sha256(data: Data((isNamed ? "audio" : "other").utf8)))
        try remote.context.save()
        let context = try emptyContext()
        let peer = UUID()
        SyncEngine.merge(
            remote: try remote.manifest(), remotePeerUUID: peer, context: context, manager: P2PManager.shared)

        let tokens = try #require(remote.entry.tokens)
        for (kind, data) in [
            ("body", Data(remote.entry.body.utf8)), ("tokens", tokens), ("audio", Data("audio".utf8)),
        ] {
            let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
            try data.write(to: url)
            SyncEngine.handleReceivedResource(
                name: "\(kind):\(remote.entry.id.uuidString)", at: url, fromPeerUUID: peer, context: context,
                manager: P2PManager.shared)
        }

        let entry = try context.fetch(FetchDescriptor<Entry>()).first
        defer { if let entry { AudioLibrary.removeAudio(from: entry) } }
        #expect((entry != nil) == isNamed)
        #expect(entry?.timingsAreCurrent ?? true)
    }

    /// A restore may bring the entry while its resources are still arriving from a peer.
    @Test func entryThatAppearedDuringTheTransferIsNotOverwritten() throws {
        let remote = try Library(continuous: true, finishedAt: earlier, updatedAt: earlier)
        let context = try emptyContext()
        let peer = UUID()
        SyncEngine.merge(
            remote: try remote.manifest(), remotePeerUUID: peer, context: context, manager: P2PManager.shared)

        let restored = Entry(id: remote.entry.id, title: "Restored", body: "restored body")
        restored.finishedAt = later
        restored.finishedUpdatedAt = later
        context.insert(restored)
        try context.save()
        let body = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try Data(remote.entry.body.utf8).write(to: body)
        SyncEngine.handleReceivedResource(
            name: "body:\(remote.entry.id.uuidString)", at: body, fromPeerUUID: peer, context: context,
            manager: P2PManager.shared)

        let entries = try context.fetch(FetchDescriptor<Entry>())
        #expect(entries.map(\.title) == ["Restored"])
        #expect(entries.first?.finishedAt == later)
    }
}

@MainActor
@Suite struct DatedFieldsBackupTests {
    @Test func backupRestoresDatedFields() async throws {
        let source = try Library(continuous: true, finishedAt: earlier, updatedAt: later)
        let archive = try await BackupManager.shared.createBackup(modelContext: source.context)
        defer { try? FileManager.default.removeItem(at: archive) }

        let restored = try emptyContext()
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: restored)

        let folder = try #require(try restored.fetch(FetchDescriptor<Folder>()).first)
        let entry = try #require(try restored.fetch(FetchDescriptor<Entry>()).first)
        #expect(folder.continuousPlayback == true)
        #expect(folder.continuousPlaybackUpdatedAt == later)
        #expect(entry.finishedAt == earlier)
        #expect(entry.finishedUpdatedAt == later)
    }

    /// The records themselves are equally old, so only the dates of the fields decide.
    @Test func restoreTakesNewerValuesIncludingClearedOnes() async throws {
        let source = try Library(continuous: false, finishedAt: nil, updatedAt: later)
        let archive = try await BackupManager.shared.createBackup(modelContext: source.context)
        defer { try? FileManager.default.removeItem(at: archive) }
        let local = try Library(continuous: true, finishedAt: earlier, updatedAt: earlier, sharing: source)

        try await BackupManager.shared.restoreBackup(from: archive, modelContext: local.context)

        local.expect(continuous: false, finishedAt: nil, updatedAt: later)
    }

    @Test func restoreKeepsNewerLocalValues() async throws {
        let source = try Library(continuous: false, finishedAt: nil, updatedAt: earlier)
        let archive = try await BackupManager.shared.createBackup(modelContext: source.context)
        defer { try? FileManager.default.removeItem(at: archive) }
        let local = try Library(continuous: true, finishedAt: later, updatedAt: later, sharing: source)

        try await BackupManager.shared.restoreBackup(from: archive, modelContext: local.context)

        local.expect(continuous: true, finishedAt: later, updatedAt: later)
    }
}

@Test func equalSortOrdersAreOrderedByCreationDateThenID() {
    let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    let second = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    let entries = [
        Entry(title: "last", body: "", createdAt: earlier, sortOrder: 1),
        Entry(id: second, title: "third", body: "", createdAt: later),
        Entry(id: first, title: "second", body: "", createdAt: later),
        Entry(title: "first", body: "", createdAt: earlier),
    ]

    #expect(entries.inLibraryOrder().map(\.title) == ["first", "second", "third", "last"])
}

/// One folder with one entry. Copies made with `sharing` are the same records at the same version.
@MainActor
private struct Library {
    let context: ModelContext
    let folder: Folder
    let entry: Entry

    init(continuous: Bool, finishedAt: Date?, updatedAt: Date?, sharing other: Library? = nil) throws {
        context = try emptyContext()
        folder = Folder(id: other?.folder.id ?? UUID(), name: "Folder", createdAt: edited, updatedAt: edited)
        entry = Entry(
            id: other?.entry.id ?? UUID(), title: "Entry", body: "body", createdAt: edited, updatedAt: edited,
            folder: folder)
        entry.bodyHash = FileHashing.sha256(string: entry.body)
        folder.continuousPlayback = continuous
        folder.continuousPlaybackUpdatedAt = updatedAt
        entry.finishedAt = finishedAt
        entry.finishedUpdatedAt = updatedAt
        context.insert(folder)
        context.insert(entry)
        try context.save()
    }

    /// As it arrives over the wire.
    func manifest() throws -> SyncManifest {
        let built = try #require(SyncManifest.build(from: context))
        return try JSONDecoder().decode(SyncManifest.self, from: JSONEncoder().encode(built))
    }

    func merge(_ manifest: SyncManifest) throws {
        SyncEngine.merge(remote: manifest, remotePeerUUID: UUID(), context: context, manager: P2PManager.shared)
    }

    func expect(continuous: Bool, finishedAt: Date?, updatedAt: Date?) {
        #expect(folder.continuousPlayback == continuous)
        #expect(folder.continuousPlaybackUpdatedAt == updatedAt)
        #expect(entry.finishedAt == finishedAt)
        #expect(entry.finishedUpdatedAt == updatedAt)
    }
}

private func emptyContext() throws -> ModelContext {
    ModelContext(
        try ModelContainer(
            for: Folder.self, Entry.self, Tombstone.self, Note.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
}

@MainActor
struct FolderPropertiesTests {
    @Test func newFolderKeepsItsDefaultWhenContinuousPlaybackIsOn() {
        let folder = Folder(name: "New")

        let changed = folder.applyContinuousPlaybackChoice(true, now: later)

        #expect(!changed)
        #expect(folder.continuousPlayback)
        #expect(folder.continuousPlaybackUpdatedAt == nil)
    }

    @Test func newFolderGetsDatedValueWhenContinuousPlaybackIsTurnedOff() {
        let folder = Folder(name: "New")

        #expect(folder.applyContinuousPlaybackChoice(false, now: later))

        #expect(folder.continuousPlayback == false)
        #expect(folder.continuousPlaybackUpdatedAt == later)
    }

    @Test func unchangedChoiceDoesNotTouchTheDate() {
        let folder = Folder(name: "Old")
        folder.setContinuousPlayback(true, now: earlier)

        #expect(!folder.applyContinuousPlaybackChoice(true, now: later))

        #expect(folder.continuousPlaybackUpdatedAt == earlier)
    }

    @Test func changedChoiceBeatsALaterDateFromAnotherDevice() {
        let folder = Folder(name: "Old")
        folder.mergeContinuousPlayback(true, updatedAt: later)

        #expect(folder.applyContinuousPlaybackChoice(false, now: earlier))

        #expect(folder.continuousPlayback == false)
        #expect(folder.continuousPlaybackUpdatedAt! > later)
    }
}
