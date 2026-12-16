import Foundation
import SwiftData
import Testing

@testable import Koro

/// Files are written and read off the main actor; what comes back must match what went in.
@MainActor
@Test func restoredBackupMatchesTheExportedLibrary() async throws {
    let fm = FileManager.default
    let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let audioBytes = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 13) })
    let sourceAudio = documents.appending(path: "\(UUID().uuidString).m4a")
    try audioBytes.write(to: sourceAudio)
    var cleanup = [sourceAudio]
    defer { cleanup.forEach { try? fm.removeItem(at: $0) } }

    let source = try ModelContext(inMemoryContainer())
    let folder = Folder(name: "Папка")
    let body = "Ünïcode 👋🏽 body\nsecond line"
    let entry = Entry(title: "Глава 1", body: body, folder: folder)
    entry.tokens = Data(#"[{"word":"Ünïcode"}]"#.utf8)
    entry.audioFileURL = sourceAudio
    entry.lastPosition = 12.5
    let note = Note(entryId: entry.id, quote: "👋🏽", comment: "wave", range: NSRange(location: 8, length: 4))
    source.insert(folder)
    source.insert(entry)
    source.insert(note)
    try source.save()

    // Snapshots are taken while preparing; a sync replacing the audio after that must not reach the archive.
    let prepared = try BackupManager.shared.prepareBackup(modelContext: source)
    let replacement = documents.appending(path: "\(UUID().uuidString).m4a")
    try Data("regenerated".utf8).write(to: replacement)
    _ = try fm.replaceItemAt(sourceAudio, withItemAt: replacement)
    let archive = try await BackupManager.writeArchive(prepared)
    cleanup.append(archive)

    let restored = try ModelContext(inMemoryContainer())
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: restored)

    let entries = try restored.fetch(FetchDescriptor<Entry>())
    let restoredEntry = try #require(entries.first)
    #expect(entries.count == 1)
    #expect(restoredEntry.id == entry.id)
    #expect(restoredEntry.title == "Глава 1")
    #expect(restoredEntry.body == body)
    #expect(restoredEntry.bodyHash == FileHashing.sha256(string: body))
    #expect(restoredEntry.tokens == entry.tokens)
    #expect(restoredEntry.lastPosition == 12.5)
    #expect(restoredEntry.folder?.name == "Папка")

    let restoredAudio = try #require(restoredEntry.audioFileURL)
    cleanup.append(restoredAudio)
    #expect(restoredAudio != sourceAudio)
    #expect(try Data(contentsOf: restoredAudio) == audioBytes)
    #expect(restoredEntry.audioHash == FileHashing.sha256(data: audioBytes))
    #expect(restoredEntry.fileSize == Int64(audioBytes.count))

    let notes = try restored.fetch(FetchDescriptor<Note>())
    #expect(notes.map(\.id) == [note.id])
    #expect(notes.first?.comment == "wave")
}

/// Only entries the backup updates are read; a newer local entry keeps its text and audio.
@MainActor
@Test func restoreLeavesNewerLocalEntriesAlone() async throws {
    let fm = FileManager.default
    let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let sourceAudio = documents.appending(path: "\(UUID().uuidString).m4a")
    try Data("archived audio".utf8).write(to: sourceAudio)
    var cleanup = [sourceAudio]
    defer { cleanup.forEach { try? fm.removeItem(at: $0) } }

    let source = try ModelContext(inMemoryContainer())
    let archived = Entry(title: "Archived", body: "archived body", updatedAt: .now.addingTimeInterval(-60))
    archived.audioFileURL = sourceAudio
    source.insert(archived)
    try source.save()
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    cleanup.append(archive)

    let local = try ModelContext(inMemoryContainer())
    local.insert(Entry(id: archived.id, title: "Local", body: "local body"))
    try local.save()
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: local)

    let entry = try #require(try local.fetch(FetchDescriptor<Entry>()).first)
    #expect(entry.body == "local body")
    #expect(entry.title == "Local")
    #expect(entry.audioFileURL == nil)
}

/// A hand-edited archive may list an entry twice; the newest record is restored with its own text.
@MainActor
@Test func duplicateEntryRecordsRestoreTheNewestWithItsOwnText() async throws {
    let fm = FileManager.default
    let dir = URL.temporaryDirectory.appending(path: "dup-\(UUID().uuidString)")
    try fm.createDirectory(at: dir.appending(path: "texts"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    try Data("new body".utf8).write(to: dir.appending(path: "texts/new.txt"))
    try Data("old body".utf8).write(to: dir.appending(path: "texts/old.txt"))
    let id = UUID().uuidString
    let manifest: [String: Any] = [
        "version": 1,
        "items": [
            ["type": "entry", "id": id, "title": "New", "updatedAt": 200.0, "text_filename": "new.txt"],
            ["type": "entry", "id": id, "title": "Old", "updatedAt": 100.0, "text_filename": "old.txt"],
        ],
    ]
    try JSONSerialization.data(withJSONObject: manifest).write(to: dir.appending(path: "manifest.json"))

    let archive = URL.temporaryDirectory.appending(path: "dup-\(UUID().uuidString).korobackup")
    defer { try? fm.removeItem(at: archive) }
    var coordinatorError: NSError?
    var zipError: Error?
    NSFileCoordinator().coordinate(readingItemAt: dir, options: .forUploading, error: &coordinatorError) {
        do { try fm.copyItem(at: $0, to: archive) } catch { zipError = error }
    }
    if let error = coordinatorError ?? zipError { throw error }

    let context = try ModelContext(inMemoryContainer())
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: context)

    let entries = try context.fetch(FetchDescriptor<Entry>())
    #expect(entries.count == 1)
    #expect(entries.first?.title == "New")
    #expect(entries.first?.body == "new body")
}

private func inMemoryContainer() throws -> ModelContainer {
    try ModelContainer(
        for: Folder.self, Entry.self, Tombstone.self, Note.self,
        configurations: ModelConfiguration(isStoredInMemoryOnly: true))
}
