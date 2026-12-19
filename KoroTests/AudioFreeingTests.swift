import BookImport
import Foundation
import SwiftData
import Testing

@testable import Koro

/// Phase 4a, step 7 (docs/books-speech.md, decisions 19 and 20): freeing generated audio on this device, and what
/// sync and restore do with the local state.
@MainActor
@Suite(.serialized) struct AudioFreeingTests {
    private func container() throws -> ModelContainer {
        try ModelContainer(
            for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    /// An entry with generated audio on disk, timings and a position in it.
    private func generatedEntry(in context: ModelContext, origin: AudioOrigin? = nil) throws -> (Entry, URL) {
        let entry = Entry(title: "Chapter", body: "alpha beta gamma delta")
        entry.version = 3
        context.insert(entry)
        let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appending(path: "\(UUID().uuidString).caf")
        try FileManager.default.moveItem(at: try BookLibrary.silence(), to: file)
        let words = BookLibrary.evenWords(of: entry.projection.text, duration: 1)
        try AudioLibrary.install(
            file, as: file, in: entry, tokens: try JSONEncoder().encode(words),
            timingsIdentity: entry.projection.identity, hash: "hash-1",
            update: {
                $0.audioOrigin =
                    origin
                    ?? SpeechInput.origin(
                        textIdentity: $0.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
            },
            commit: { try context.save() })
        entry.version = 3
        entry.recordPosition(
            seconds: 0.55, duration: 1, words: { words }, text: { entry.projection })
        return (entry, file)
    }

    // MARK: Free

    @Test func freeingDeletesTheFileAndKeepsEverythingElse() throws {
        let context = ModelContext(try container())
        let (entry, file) = try generatedEntry(in: context)
        let before = (
            entry.audioHash, entry.fileSize, entry.tokens, entry.lastPosition, entry.lastPositionAudioHash,
            entry.audioOrigin, entry.version
        )
        var announced: [AudioLibrary.Change.Kind] = []
        let id = entry.id
        let token = NotificationCenter.default.addObserver(for: AudioLibrary.Change.self) { change in
            if change.entryID == id { announced.append(change.kind) }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        try AudioLibrary.free(entry)

        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(entry.audioFileURL == nil)
        #expect(entry.localAudioState == .evicted)
        #expect(entry.audioHash == before.0 && entry.fileSize == before.1 && entry.tokens == before.2)
        #expect(entry.lastPosition == before.3 && entry.lastPositionAudioHash == before.4)
        #expect(entry.audioOrigin == before.5)
        #expect(entry.version == before.6)  // no other device is told
        #expect(announced == [.freed])
        // The place was kept as text before the file went.
        #expect(entry.textOffset != nil)
    }

    @Test func audioFromAFileAndChaptersWithoutAFileCannotBeFreed() throws {
        let context = ModelContext(try container())
        let (fromFile, file) = try generatedEntry(in: context, origin: .userFile(name: "a.mp3"))
        #expect(throws: AudioLibrary.FreeFailure.notGenerated) { try AudioLibrary.free(fromFile) }
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(fromFile.localAudioState == .available)

        let (generated, _) = try generatedEntry(in: context)
        try AudioLibrary.free(generated)
        #expect(throws: AudioLibrary.FreeFailure.noFile) { try AudioLibrary.free(generated) }
        let empty = Entry(title: "Empty", body: "text")
        #expect(throws: AudioLibrary.FreeFailure.notGenerated) { try AudioLibrary.free(empty) }
    }

    @Test func askingForFreedAudioMakesItMissingForTheNextSync() throws {
        let context = ModelContext(try container())
        let (entry, _) = try generatedEntry(in: context)
        AudioLibrary.requestFetch(of: entry)
        #expect(entry.localAudioState == .available)  // not freed: nothing to ask for
        try AudioLibrary.free(entry)
        AudioLibrary.requestFetch(of: entry)
        #expect(entry.localAudioState == .missing)
        #expect(entry.audioHash == "hash-1")
    }

    @Test func aBookWaitsAtAChapterFreedWhileItPlays() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        defer { library.cleanUp() }
        let entry = library.entries[0]
        try library.installAudio(in: entry)
        entry.audioOrigin = SpeechInput.origin(
            textIdentity: entry.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
        library.session.play(entry.id)
        try await library.settle()

        try AudioLibrary.free(entry)
        #expect(library.session.state == .waiting)
        #expect(library.session.waitingStatus?.decision == .freed(.generate))
        // Freed audio can be fetched from another device, next to making it here.
        #expect(library.session.waitingStatus?.actions == [.fetch, .generate])
        #expect(entry.audioHash != nil)  // the chapter still has its audio, elsewhere

        library.session.performWaitingAction(.fetch)
        #expect(entry.localAudioState == .missing)
        #expect(library.session.waitingStatus?.decision == .missing(.generate))
        #expect(library.session.waitingStatus?.actions == [.generate])
        #expect(library.session.waitingStatus?.text.contains("next sync") == true)
    }

    @Test func theChapterThePlayerHoldsIsNotFreed() async throws {
        let library = try BookLibrary(chapters: [.silent, .silent], speech: true)
        defer { library.cleanUp() }
        let queue = try #require(library.queue)
        for entry in library.entries {
            try library.installAudio(in: entry)
            entry.audioOrigin = SpeechInput.origin(
                textIdentity: entry.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
        }
        let playing = library.entries[0]
        library.session.play(playing.id)
        try await library.settle()

        let result = BookAudioCommands.free(library.entries, queue: queue, session: library.session)
        #expect(result == .init(freed: 1, playing: 1))
        #expect(playing.localAudioState == .available)
        #expect(playing.audioFileURL != nil)
        #expect(library.entries[1].localAudioState == .evicted)
        #expect(library.session.state != .waiting)

        // Paused, it can be freed.
        library.session.pause()
        #expect(
            BookAudioCommands.free([playing], queue: queue, session: library.session) == .init(freed: 1, playing: 0))
    }

    // MARK: The local state

    @Test func theLocalStateFollowsWhatIsHere() throws {
        let context = ModelContext(try container())
        let (entry, file) = try generatedEntry(in: context)
        entry.localAudioState = .none
        entry.reconcileLocalAudioState()
        #expect(entry.localAudioState == .available)

        try FileManager.default.removeItem(at: file)
        entry.reconcileLocalAudioState()
        #expect(entry.localAudioState == .missing)

        entry.localAudioState = .evicted
        entry.reconcileLocalAudioState()
        #expect(entry.localAudioState == .evicted)  // freed stays freed

        entry.audioHash = nil
        entry.reconcileLocalAudioState()
        #expect(entry.localAudioState == LocalAudioState.none)
    }

    // MARK: Restore

    @Test func aRestoreWithoutAChaptersFileMakesItsAudioMissingAndKeepsTheOthersEmpty() async throws {
        let source = ModelContext(try container())
        let folder = Folder(name: "Book")
        source.insert(folder)
        let (freed, _) = try generatedEntry(in: source)
        freed.folder = folder
        let never = Entry(title: "Never", body: "no audio", folder: folder)
        source.insert(never)
        try AudioLibrary.free(freed)
        try source.save()

        let archive = try await BackupManager.shared.createBackup(modelContext: source)
        defer { try? FileManager.default.removeItem(at: archive) }
        let restored = ModelContext(try container())
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: restored)

        let entries = try restored.fetch(FetchDescriptor<Entry>())
        let again = try #require(entries.first { $0.id == freed.id })
        #expect(again.audioHash == "hash-1")
        #expect(again.fileSize == freed.fileSize)
        #expect(again.audioOrigin == freed.audioOrigin)
        #expect(again.localAudioState == .missing)
        #expect(again.audioFileURL == nil)
        let untouched = try #require(entries.first { $0.id == never.id })
        #expect(untouched.audioHash == nil)
        #expect(untouched.localAudioState == LocalAudioState.none)
    }

    // MARK: Sync

    private func record(of entry: Entry, hash: String, version: Int64) -> SyncManifest.EntryRecord {
        SyncManifest.EntryRecord(
            id: entry.id, folderId: nil, title: entry.title, createdAt: entry.createdAt, version: version,
            observedVersion: version, updatedAt: Date(timeIntervalSince1970: 500), sortOrder: 0, fileSize: 77,
            audioHash: hash, tokensHash: entry.tokensHash,
            audioOrigin: SpeechInput.origin(
                textIdentity: entry.textIdentity, voice: "bf_emma", speed: 1, modelVersion: "r"),
            bodyHash: entry.bodyHash, lastPosition: nil, lastPositionUpdatedAt: nil)
    }

    /// An update never fetches freed audio, also when the peer's hash changed: the state stays freed.
    @Test func anUpdateWithOtherAudioDoesNotFetchFreedAudio() throws {
        let context = ModelContext(try container())
        let (entry, _) = try generatedEntry(in: context)
        entry.bodyHash = FileHashing.sha256(string: entry.body)
        try AudioLibrary.free(entry)
        let newer = record(of: entry, hash: "hash-2", version: 9)

        SyncEngine.merge(
            remote: SyncManifest(folders: [], entries: [newer], tombstones: [], notes: []),
            remotePeerUUID: UUID(), context: context, manager: P2PManager.shared)

        // Applied at once: nothing is waited for, and nothing is fetched.
        #expect(entry.audioHash == "hash-2")
        #expect(entry.fileSize == 77)
        #expect(entry.version == 9)
        #expect(entry.localAudioState == .evicted)
        #expect(entry.audioFileURL == nil)
    }

    /// Where the file is here, the same update waits for the peer's audio and changes nothing until it comes.
    @Test func anUpdateWithOtherAudioWaitsForItWhereTheFileIsHere() throws {
        let context = ModelContext(try container())
        let (entry, _) = try generatedEntry(in: context)
        entry.bodyHash = FileHashing.sha256(string: entry.body)
        let newer = record(of: entry, hash: "hash-2", version: 9)

        SyncEngine.merge(
            remote: SyncManifest(folders: [], entries: [newer], tombstones: [], notes: []),
            remotePeerUUID: UUID(), context: context, manager: P2PManager.shared)

        #expect(entry.audioHash == "hash-1")
        #expect(entry.localAudioState == .available)
        SyncEngine.discardAllPending()
    }
}
