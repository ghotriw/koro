import Foundation
import SwiftData
import Testing

@testable import Koro

/// Revisions are kept per entry id, so tests with their own entries don't interfere.
@MainActor
@Suite struct AudioLibraryTests {
    private let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    private func staged(_ text: String) throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).m4a")
        try Data(text.utf8).write(to: url)
        return url
    }

    /// The launch backfill may still be hashing audio that has just been replaced.
    @Test func backfillDropsTheHashOfReplacedAudio() async throws {
        let entry = Entry(title: "Entry", body: "body")
        let destination = documents.appending(path: "\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: destination) }
        try Data(String(repeating: "a", count: 4_000_000).utf8).write(to: destination)
        entry.audioFileURL = destination

        FileHashing.backfillHashes(entries: [entry], folders: [])
        try AudioLibrary.install(staged("b"), as: destination, in: entry, tokens: nil, hash: "new") { _ in }
        try await Task.sleep(for: .seconds(1))

        #expect(entry.audioHash == "new")
        #expect(entry.fileSize == 1)
    }

    /// Listeners see the entry with its new audio and the position the caller chose.
    @Test func changeIsAnnouncedOnceTheEntryIsFinal() throws {
        let entry = Entry(title: "Entry", body: "body")
        entry.lastPosition = 30
        let destination = documents.appending(path: "\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: destination) }
        var seen: [(AudioLibrary.Change.Kind, URL?, TimeInterval?)] = []
        let id = entry.id
        let token = NotificationCenter.default.addObserver(for: AudioLibrary.Change.self) {
            change in
            if change.entryID == id { seen.append((change.kind, entry.audioFileURL, entry.lastPosition)) }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        try AudioLibrary.install(staged("audio"), as: destination, in: entry, tokens: nil, hash: "h") {
            $0.lastPosition = nil
        }
        entry.lastPosition = 10
        AudioLibrary.removeAudio(from: entry)

        #expect(seen.map(\.0) == [.installed, .removed])
        #expect(seen.map(\.1) == [destination, nil])
        #expect(seen.map(\.2) == [nil, nil])
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    /// A caller that rolls back must not have listeners loading the file it is about to remove.
    @Test func failedCommitIsNotAnnouncedAndKeepsTheReplacedFile() throws {
        let entry = Entry(title: "Entry", body: "body")
        let old = documents.appending(path: "\(UUID().uuidString).m4a")
        let new = documents.appending(path: "\(UUID().uuidString).m4a")
        defer { [old, new].forEach { try? FileManager.default.removeItem(at: $0) } }
        try AudioLibrary.install(staged("old"), as: old, in: entry, tokens: nil, hash: "old") { _ in }
        var announced = 0
        let id = entry.id
        let token = NotificationCenter.default.addObserver(for: AudioLibrary.Change.self) { change in
            if change.entryID == id { announced += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        #expect(throws: CocoaError.self) {
            try AudioLibrary.install(
                staged("new"), as: new, in: entry, tokens: nil, hash: "new", update: { _ in },
                commit: { throw CocoaError(.fileWriteUnknown) })
        }

        #expect(announced == 0)
        #expect(FileManager.default.fileExists(atPath: old.path))
    }

    /// Generated audio is named by entry and hash: regenerating different audio never writes to the current file,
    /// so a failed commit leaves the previous audio playable and the entry intact.
    @Test func regeneratedAudioHasAnotherNameAndAFailedCommitKeepsThePreviousFileAndEntry() throws {
        let entry = Entry(title: "Entry", body: "body")
        let id = entry.id
        let oldName = TTSService.audioFileName(entryID: id, audioHash: "aaaaaaaa11")
        let newName = TTSService.audioFileName(entryID: id, audioHash: "bbbbbbbb22")
        #expect(oldName == TTSService.audioFileName(entryID: id, audioHash: "aaaaaaaa11"))
        #expect(oldName != newName)
        let old = documents.appending(path: oldName)
        let new = documents.appending(path: newName)
        defer { [old, new].forEach { try? FileManager.default.removeItem(at: $0) } }
        try AudioLibrary.install(staged("old"), as: old, in: entry, tokens: Data("[1]".utf8), hash: "aaaaaaaa11") { _ in
        }

        #expect(throws: CocoaError.self) {
            try AudioLibrary.install(
                staged("new"), as: new, in: entry, tokens: nil, hash: "bbbbbbbb22", update: { _ in },
                commit: { throw CocoaError(.fileWriteUnknown) })
        }
        #expect(try String(contentsOf: old, encoding: .utf8) == "old")
        #expect(entry.audioHash == "aaaaaaaa11" || entry.audioHash == "bbbbbbbb22")
        #expect(FileManager.default.fileExists(atPath: old.path))
    }

    @Test(arguments: ["../outside.m4a", "audio/../../outside.m4a", "link.m4a", ""])
    func importRejectsFilesOutsideTheArchive(name: String) throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createSymbolicLink(
            at: directory.appending(path: "link.m4a"), withDestinationURL: staged("outside"))

        #expect(throws: (any Error).self) { try ImportArchive.file(name, in: directory) }
        #expect(try ImportArchive.file("audio.m4a", in: directory).lastPathComponent == "audio.m4a")
    }

    /// Moving a link would leave the entry pointing into the removed extraction directory.
    @Test func importRejectsALinkToAFileInsideTheArchive() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("audio".utf8).write(to: directory.appending(path: "real.m4a"))
        try FileManager.default.createSymbolicLink(
            atPath: directory.appending(path: "link.m4a").path, withDestinationPath: "real.m4a")

        #expect(throws: (any Error).self) { try ImportArchive.file("link.m4a", in: directory) }
    }

    @Test func failedInstallLeavesTheEntryAlone() throws {
        let entry = Entry(title: "Entry", body: "body")
        entry.audioHash = "old"
        let missing = URL.temporaryDirectory.appending(path: "missing-\(UUID().uuidString).m4a")
        var updated = false

        #expect(throws: (any Error).self) {
            try AudioLibrary.install(
                missing, as: documents.appending(path: "\(UUID().uuidString).m4a"), in: entry, tokens: nil, hash: "new"
            ) { _ in updated = true }
        }

        #expect(!updated)
        #expect(entry.audioHash == "old")
        #expect(entry.audioFileURL == nil)
    }

    /// An interrupted regeneration or a damaged file can leave a hash that no longer matches the bytes.
    @Test func restoreReplacesAFileThatOnlyItsHashVouchesFor() async throws {
        let container = try ModelContainer(
            for: Folder.self, Entry.self, Tombstone.self, Note.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let entry = Entry(title: "Entry", body: "body", updatedAt: .now.addingTimeInterval(-60))
        context.insert(entry)
        let destination = documents.appending(path: "\(UUID().uuidString).m4a")
        try AudioLibrary.install(
            staged("audio"), as: destination, in: entry, tokens: nil,
            hash: FileHashing.sha256(data: Data("audio".utf8))
        ) { _ in }
        try context.save()
        let archive = try await BackupManager.shared.createBackup(modelContext: context)
        defer { try? FileManager.default.removeItem(at: archive) }
        try Data("damaged".utf8).write(to: destination)
        // Make the backup's record the newer one.
        entry.updatedAt = .now.addingTimeInterval(-120)
        try context.save()

        try await BackupManager.shared.restoreBackup(from: archive, modelContext: context)

        defer { AudioLibrary.removeAudio(from: entry) }
        let restored = try #require(entry.audioFileURL)
        #expect(try Data(contentsOf: restored) == Data("audio".utf8))
    }
}
