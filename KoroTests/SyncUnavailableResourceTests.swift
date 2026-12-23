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
            name: name, at: url, from: peer, context: context)
    }

    /// The peer's newer version of `entry`, as a text edit leaves it: new body, and either no audio at all
    /// (the edit dropped it) or the given audio.
    private static func editedRecord(
        of entry: Entry, audioHash: String?, fileSize: Int64?, audioIsShared: Bool = false
    ) throws -> SyncManifest {
        let text = MarkdownProjection.make(body: "edited").identity
        let tokens = audioHash == nil ? Data() : try editedTokens()
        return SyncManifest(
            folders: [],
            entries: [
                SyncManifest.EntryItem(
                    record: EntryRecord(
                        id: entry.id, folderId: nil, title: "Edited", createdAt: entry.createdAt, version: 2,
                        observedVersion: 2, updatedAt: Date(timeIntervalSince1970: 200), sortOrder: 0,
                        fileSize: fileSize, audioHash: audioHash, tokensHash: FileHashing.sha256(data: tokens),
                        audioOrigin: nil, bodyHash: FileHashing.sha256(string: "edited"),
                        lastPosition: nil,
                        lastPositionUpdatedAt: nil, tokensProjectionVersion: text.version, tokensTextHash: text.hash,
                        tokensAudioHash: audioHash), audioIsShared: audioIsShared)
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
        entry.localAudioState = audioFile == nil ? .missing : .available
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

        let peer = UUID()
        defer { SyncEngine.discard(from: peer) }

        try SyncEngine.merge(
            published: Self.editedRecord(of: entry, audioHash: nil, fileSize: nil), by: peer, context: context)
        try Self.receive("body:\(entry.id.uuidString)", Data("edited".utf8), from: peer, context: context)
        try Self.receive("tokens:\(entry.id.uuidString)", from: peer, context: context)

        #expect(SyncEngine.needs(from: peer).isEmpty)
        #expect(entry.title == "Edited")
        #expect(entry.body == "edited")
        #expect(entry.version == 2)
        #expect(entry.audioFileURL == nil)
        #expect(entry.audioHash == nil)
        #expect(entry.tokens == nil)
        #expect(!fm.fileExists(atPath: audio.path))
    }

    /// The peer shared newer audio, whose object cannot be had now: the entry stays as it was, and the next sync asks
    /// again.
    @MainActor
    @Test func unavailableAudioEndsTheWaitAndLeavesTheEntryAlone() throws {
        let audio = URL.documentsDirectory.appending(path: "\(UUID().uuidString).m4a")
        try Data("audio".utf8).write(to: audio)
        defer { try? FileManager.default.removeItem(at: audio) }
        // Another suite may have left a transfer unfinished.
        SyncEngine.discardAllPending()
        let context = try Self.inMemoryContext()
        let entry = try Self.localEntry(in: context, audioFile: audio)

        let peer = UUID()
        defer { SyncEngine.discard(from: peer) }

        try SyncEngine.merge(
            published: Self.editedRecord(
                of: entry, audioHash: "remote-audio", fileSize: 123, audioIsShared: true), by: peer, context: context)
        try Self.receive("body:\(entry.id.uuidString)", Data("edited".utf8), from: peer, context: context)
        try Self.receive("tokens:\(entry.id.uuidString)", try Self.editedTokens(), from: peer, context: context)
        #expect(!SyncEngine.needs(from: peer).isEmpty)

        // Not waiting for a cover, so this one is ignored.
        SyncEngine.resourceUnavailable("cover:\(UUID().uuidString)", from: peer, context: context)
        #expect(!SyncEngine.needs(from: peer).isEmpty)

        // Another peer may lack the audio while this one is sending it.
        SyncEngine.resourceUnavailable("audio:\(entry.id.uuidString)", from: UUID(), context: context)
        #expect(!SyncEngine.needs(from: peer).isEmpty)

        SyncEngine.resourceUnavailable("audio:\(entry.id.uuidString)", from: peer, context: context)
        #expect(SyncEngine.needs(from: peer).isEmpty)
        #expect(entry.title == "Local")
        #expect(entry.body == "local body")
        #expect(entry.audioHash == "local-audio")
        #expect(entry.version == 1)
    }

    /// The peer has an entry whose audio nobody shared. The entry arrives with its text, its audio missing.
    @MainActor
    @Test func aNewEntryWithoutItsAudioFileArrivesWithItsText() throws {
        // Another suite may have left a transfer unfinished.
        SyncEngine.discardAllPending()
        let context = try Self.inMemoryContext()
        let remote = Entry(title: "Remote", body: "edited")
        let peer = UUID()
        defer { SyncEngine.discard(from: peer) }

        let manifest = try Self.editedRecord(of: remote, audioHash: "remote-audio", fileSize: 123)
        try SyncEngine.merge(published: manifest, by: peer, context: context)
        #expect(try context.fetch(FetchDescriptor<Entry>()).isEmpty)
        try Self.receive("body:\(remote.id.uuidString)", Data("edited".utf8), from: peer, context: context)
        try Self.receive("tokens:\(remote.id.uuidString)", try Self.editedTokens(), from: peer, context: context)

        let entry = try #require(try context.fetch(FetchDescriptor<Entry>()).first)
        #expect(entry.id == remote.id && entry.body == "edited" && entry.version == 2)
        #expect(entry.localAudioState == .missing)

        try SyncEngine.awaitMissingAudio(in: manifest, from: peer, context: context)
        #expect(SyncEngine.needs(from: peer).map(\.name) == ["audio:\(remote.id.uuidString)"])
        SyncEngine.resourceUnavailable("audio:\(remote.id.uuidString)", from: peer, context: context)
        #expect(SyncEngine.needs(from: peer).isEmpty)
        #expect(entry.audioHash == "remote-audio" && entry.audioFileURL == nil)
        #expect(entry.localAudioState == .missing)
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

        let peer = UUID()
        defer { SyncEngine.discard(from: peer) }

        let remote = SyncManifest(
            folders: [
                SyncManifest.FolderItem(
                    record: FolderRecord(
                        id: folder.id, name: "Renamed", createdAt: folder.createdAt, version: 2, observedVersion: 2,
                        updatedAt: Date(timeIntervalSince1970: 200), iconName: "folder.fill",
                        coverHash: "remote-cover", sortOrder: 0, continuousPlayback: true))
            ],
            entries: [], tombstones: [], notes: [])
        try SyncEngine.merge(published: remote, by: peer, context: context)
        #expect(!SyncEngine.needs(from: peer).isEmpty)
        #expect(folder.version == 2)

        SyncEngine.resourceUnavailable("cover:\(folder.id.uuidString)", from: peer, context: context)
        #expect(SyncEngine.needs(from: peer).isEmpty)
        #expect(folder.coverHash == nil)
        // The next sync asks again.
        #expect(folder.awaitedCoverHash == "remote-cover")
    }
}
