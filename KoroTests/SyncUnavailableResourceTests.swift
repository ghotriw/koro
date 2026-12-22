import Foundation
import SwiftData
import Testing

@testable import Koro

/// SyncEngine keeps its pending state in statics, so these run one at a time.
@Suite(.serialized) struct SyncUnavailableResourceTests {
    private static func inMemoryContext() throws -> ModelContext {
        ModelContext(
            try ModelContainer(
                for: Folder.self, Entry.self, Tombstone.self, Note.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    }

    private static func receive(
        _ name: String, _ data: Data = Data(), from peer: UUID, context: ModelContext
    ) throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try data.write(to: url)
        SyncEngine.handleReceivedResource(
            name: name, at: url, fromPeerUUID: peer, context: context, manager: P2PManager.shared)
    }

    /// The peer's newer version of `entry`, as a text edit leaves it: new body, and either no audio at all
    /// (the edit dropped it) or the given audio.
    private static func editedRecord(
        of entry: Entry, audioHash: String?, fileSize: Int64?
    ) throws -> SyncManifest {
        let text = MarkdownProjection.make(body: "edited").identity
        let tokens = audioHash == nil ? Data() : try editedTokens()
        return SyncManifest(
            folders: [],
            entries: [
                SyncManifest.EntryRecord(
                    id: entry.id, folderId: nil, title: "Edited", createdAt: entry.createdAt, version: 2,
                    observedVersion: 2, updatedAt: Date(timeIntervalSince1970: 200), sortOrder: 0,
                    fileSize: fileSize, audioHash: audioHash, tokensHash: FileHashing.sha256(data: tokens),
                    audioOrigin: nil, bodyHash: FileHashing.sha256(string: "edited"), lastPosition: nil,
                    lastPositionUpdatedAt: nil, tokensProjectionVersion: text.version, tokensTextHash: text.hash,
                    tokensAudioHash: audioHash)
            ],
            tombstones: [], notes: [])
    }

    private static func editedTokens() throws -> Data {
        try Entry.evenTimings(of: "edited")
    }

    private static func localEntry(in context: ModelContext, audioFile: URL?) throws -> Entry {
        let entry = Entry(title: "Local", body: "local body", updatedAt: Date(timeIntervalSince1970: 100))
        entry.version = 1
        entry.audioFileURL = audioFile
        entry.audioHash = "local-audio"
        entry.fileSize = 5
        entry.setTimings(try entry.evenTimings(), for: entry.projection)
        entry.audioOrigin = SpeechInput.origin(
            textIdentity: entry.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
        entry.bodyHash = FileHashing.sha256(string: "local body")
        context.insert(entry)
        try context.save()
        return entry
    }

    /// Editing the text of an entry with generated audio drops the audio. The other device takes the edit
    /// and drops its stale audio too, instead of waiting for audio that will never come.
    @MainActor
    @Test func textEditThatDroppedTheAudioIsAppliedAndRemovesOurs() throws {
        let fm = FileManager.default
        let audio = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appending(path: "\(UUID().uuidString).m4a")
        try Data("audio".utf8).write(to: audio)
        defer { try? fm.removeItem(at: audio) }
        // Another suite may have left a transfer unfinished.
        SyncEngine.discardAllPending()
        let context = try Self.inMemoryContext()
        let entry = try Self.localEntry(in: context, audioFile: audio)

        let manager = P2PManager.shared
        let peer = UUID()
        manager.peers.append(PeerInfo(id: peer, displayName: "test", state: .exchangingManifest))
        defer { manager.peers.removeAll { $0.id == peer } }
        func peerState() -> PeerSyncState? { manager.peers.first { $0.id == peer }?.state }

        SyncEngine.merge(
            remote: try Self.editedRecord(of: entry, audioHash: nil, fileSize: nil), remotePeerUUID: peer,
            context: context, manager: manager)
        try Self.receive("body:\(entry.id.uuidString)", Data("edited".utf8), from: peer, context: context)
        try Self.receive("tokens:\(entry.id.uuidString)", from: peer, context: context)

        #expect(peerState() == .synced)
        #expect(entry.title == "Edited")
        #expect(entry.body == "edited")
        #expect(entry.version == 2)
        #expect(entry.audioFileURL == nil)
        #expect(entry.audioHash == nil)
        #expect(entry.tokens == nil)
        #expect(!fm.fileExists(atPath: audio.path))
    }

    /// The peer has a newer recording but lost its file. Its `unavailable` resource ends the wait: the sync
    /// finishes and the entry stays as it was, rather than waiting forever.
    @MainActor
    @Test func unavailableAudioEndsTheWaitAndLeavesTheEntryAlone() throws {
        // Another suite may have left a transfer unfinished.
        SyncEngine.discardAllPending()
        let context = try Self.inMemoryContext()
        let entry = try Self.localEntry(in: context, audioFile: nil)

        let manager = P2PManager.shared
        let peer = UUID()
        manager.peers.append(PeerInfo(id: peer, displayName: "test", state: .exchangingManifest))
        defer { manager.peers.removeAll { $0.id == peer } }
        func peerState() -> PeerSyncState? { manager.peers.first { $0.id == peer }?.state }

        SyncEngine.merge(
            remote: try Self.editedRecord(of: entry, audioHash: "remote-audio", fileSize: 123), remotePeerUUID: peer,
            context: context, manager: manager)
        try Self.receive("body:\(entry.id.uuidString)", Data("edited".utf8), from: peer, context: context)
        try Self.receive("tokens:\(entry.id.uuidString)", try Self.editedTokens(), from: peer, context: context)
        #expect(peerState() != .synced)

        // Not waiting for a cover, so this one is ignored.
        try Self.receive("unavailable:cover:\(UUID().uuidString)", from: peer, context: context)
        #expect(peerState() != .synced)

        // Another peer may lack the audio while this one is sending it.
        try Self.receive("unavailable:audio:\(entry.id.uuidString)", from: UUID(), context: context)
        #expect(peerState() != .synced)

        try Self.receive("unavailable:audio:\(entry.id.uuidString)", from: peer, context: context)
        #expect(peerState() == .synced)
        #expect(entry.title == "Local")
        #expect(entry.body == "local body")
        #expect(entry.audioHash == "local-audio")
        #expect(entry.version == 1)
    }

    /// The peer has an entry whose audio file it lost or freed. The entry arrives with its text, its audio missing,
    /// whether the peer says so before or after sending the text.
    @MainActor
    @Test(arguments: [true, false]) func aNewEntryWithoutItsAudioFileArrivesWithItsText(audioFirst: Bool) throws {
        // Another suite may have left a transfer unfinished.
        SyncEngine.discardAllPending()
        let context = try Self.inMemoryContext()
        let remote = Entry(title: "Remote", body: "edited")
        let manager = P2PManager.shared
        let peer = UUID()
        manager.peers.append(PeerInfo(id: peer, displayName: "test", state: .exchangingManifest))
        defer { manager.peers.removeAll { $0.id == peer } }

        SyncEngine.merge(
            remote: try Self.editedRecord(of: remote, audioHash: "remote-audio", fileSize: 123), remotePeerUUID: peer,
            context: context, manager: manager)
        let unavailable = "unavailable:audio:\(remote.id.uuidString)"
        if audioFirst { try Self.receive(unavailable, from: peer, context: context) }
        #expect(try context.fetch(FetchDescriptor<Entry>()).isEmpty)
        try Self.receive("body:\(remote.id.uuidString)", Data("edited".utf8), from: peer, context: context)
        try Self.receive("tokens:\(remote.id.uuidString)", try Self.editedTokens(), from: peer, context: context)
        if !audioFirst { try Self.receive(unavailable, from: peer, context: context) }

        let entry = try #require(try context.fetch(FetchDescriptor<Entry>()).first)
        #expect(entry.id == remote.id && entry.body == "edited" && entry.version == 2)
        #expect(entry.audioHash == "remote-audio" && entry.audioFileURL == nil)
        #expect(entry.localAudioState == .missing)
        #expect(manager.peers.first { $0.id == peer }?.state == .synced)
    }

    /// An unavailable cover ends the wait; the folder keeps its own cover.
    @MainActor
    @Test func unavailableCoverEndsTheWait() throws {
        let context = ModelContext(
            try ModelContainer(
                for: Folder.self, Entry.self, Tombstone.self, Note.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
        let folder = Folder(name: "Local", updatedAt: Date(timeIntervalSince1970: 100))
        folder.version = 1
        context.insert(folder)
        try context.save()

        let manager = P2PManager.shared
        let peer = UUID()
        manager.peers.append(PeerInfo(id: peer, displayName: "test", state: .exchangingManifest))
        defer { manager.peers.removeAll { $0.id == peer } }
        func peerState() -> PeerSyncState? { manager.peers.first { $0.id == peer }?.state }

        let remote = SyncManifest(
            folders: [
                SyncManifest.FolderRecord(
                    id: folder.id, name: "Renamed", createdAt: folder.createdAt, version: 2, observedVersion: 2,
                    updatedAt: Date(timeIntervalSince1970: 200), iconName: "folder.fill", coverImageName: "c.jpg",
                    coverHash: "remote-cover", sortOrder: 0, continuousPlayback: true)
            ],
            entries: [], tombstones: [], notes: [])
        SyncEngine.merge(remote: remote, remotePeerUUID: peer, context: context, manager: manager)
        #expect(peerState() != .synced)
        #expect(folder.version == 2)

        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try Data().write(to: url)
        SyncEngine.handleReceivedResource(
            name: "unavailable:cover:\(folder.id.uuidString)", at: url, fromPeerUUID: peer, context: context,
            manager: manager)
        #expect(peerState() == .synced)
        #expect(folder.coverHash == nil)
        // The next sync asks again.
        #expect(folder.awaitedCoverHash == "remote-cover")
    }
}
