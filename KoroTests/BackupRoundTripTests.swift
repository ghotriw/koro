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
    let manifest: [String: Any] = BackupManager.header.merging([
        "items": [
            ["type": "entry", "id": id, "title": "New", "updatedAt": 200.0, "text_filename": "new.txt"],
            ["type": "entry", "id": id, "title": "Old", "updatedAt": 100.0, "text_filename": "old.txt"],
        ]
    ]) { $1 }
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

/// A position carries its own date through a backup, so the next sync compares it fairly.
@MainActor
@Test func restoredPositionKeepsItsDate() async throws {
    let positionDate = Date(timeIntervalSince1970: 1_800_000_000)
    let source = try ModelContext(inMemoryContainer())
    let entry = Entry(title: "Entry", body: "body")
    entry.lastPosition = 42
    entry.lastPositionUpdatedAt = positionDate
    source.insert(entry)
    try source.save()
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    defer { try? FileManager.default.removeItem(at: archive) }

    let restored = try ModelContext(inMemoryContainer())
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: restored)

    let restoredEntry = try #require(try restored.fetch(FetchDescriptor<Entry>()).first)
    #expect(restoredEntry.lastPosition == 42)
    #expect(restoredEntry.lastPositionUpdatedAt == positionDate)
}

/// The entry here is newer, so its text stays, but the backup's newer position still applies.
@MainActor
@Test func newerBackupPositionAppliesWhenTheLocalEntryIsNewer() async throws {
    let source = try ModelContext(inMemoryContainer())
    let archived = Entry(title: "Archived", body: "archived body", updatedAt: .now.addingTimeInterval(-60))
    archived.lastPosition = 90
    archived.lastPositionUpdatedAt = .now
    source.insert(archived)
    try source.save()
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    defer { try? FileManager.default.removeItem(at: archive) }

    let local = try ModelContext(inMemoryContainer())
    let localEntry = Entry(id: archived.id, title: "Local", body: "local body")
    localEntry.lastPosition = 10
    localEntry.lastPositionUpdatedAt = .now.addingTimeInterval(-3600)
    local.insert(localEntry)
    try local.save()
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: local)

    let entry = try #require(try local.fetch(FetchDescriptor<Entry>()).first)
    #expect(entry.body == "local body")
    #expect(entry.lastPosition == 90)
}

/// The backup's entry is newer, but the position here is newer still: the position stays.
@MainActor
@Test func olderBackupPositionDoesNotReplaceANewerLocalOne() async throws {
    let source = try ModelContext(inMemoryContainer())
    let archived = Entry(title: "Archived", body: "archived body")
    archived.lastPosition = 90
    archived.lastPositionUpdatedAt = .now.addingTimeInterval(-3600)
    source.insert(archived)
    try source.save()
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    defer { try? FileManager.default.removeItem(at: archive) }

    let local = try ModelContext(inMemoryContainer())
    let localEntry = Entry(
        id: archived.id, title: "Local", body: "local body", updatedAt: .now.addingTimeInterval(-7200))
    localEntry.lastPosition = 10
    localEntry.lastPositionUpdatedAt = .now
    local.insert(localEntry)
    try local.save()
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: local)

    let entry = try #require(try local.fetch(FetchDescriptor<Entry>()).first)
    #expect(entry.body == "archived body")
    #expect(entry.lastPosition == 10)
}

/// Backups made before positions had a date: the position counts as of the entry's date, and only
/// when the entry itself is restored.
@MainActor
@Test func legacyBackupPositionTakesTheEntryDate() async throws {
    let fm = FileManager.default
    let dir = URL.temporaryDirectory.appending(path: "legacy-\(UUID().uuidString)")
    try fm.createDirectory(at: dir.appending(path: "texts"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    try Data("restored".utf8).write(to: dir.appending(path: "texts/restored.txt"))
    try Data("kept".utf8).write(to: dir.appending(path: "texts/kept.txt"))
    let restoredID = UUID()
    let keptID = UUID()
    let manifest: [String: Any] = BackupManager.header.merging([
        "items": [
            [
                "type": "entry", "id": restoredID.uuidString, "title": "Restored", "updatedAt": 1000.0,
                "text_filename": "restored.txt", "lastPosition": 30.0,
            ],
            [
                "type": "entry", "id": keptID.uuidString, "title": "Kept", "updatedAt": 1000.0,
                "text_filename": "kept.txt", "lastPosition": 30.0,
            ],
        ]
    ]) { $1 }
    try JSONSerialization.data(withJSONObject: manifest).write(to: dir.appending(path: "manifest.json"))
    let archive = try zipArchive(of: dir)
    defer { try? fm.removeItem(at: archive) }

    let context = try ModelContext(inMemoryContainer())
    let kept = Entry(id: keptID, title: "Kept", body: "local", updatedAt: Date(timeIntervalSince1970: 2000))
    kept.lastPosition = 5
    context.insert(kept)
    try context.save()
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: context)

    let entries = Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<Entry>()).map { ($0.id, $0) })
    let restored = try #require(entries[restoredID])
    #expect(restored.lastPosition == 30)
    #expect(restored.lastPositionUpdatedAt == Date(timeIntervalSince1970: 1000))
    #expect(entries[keptID]?.lastPosition == 5)
}

/// Seconds measured in other audio never move to this entry's audio.
@MainActor
@Test func backupPositionForOtherAudioIsIgnored() async throws {
    let source = try ModelContext(inMemoryContainer())
    let archived = Entry(title: "Archived", body: "archived body", updatedAt: .now.addingTimeInterval(-60))
    archived.audioHash = "archived audio"
    archived.lastPosition = 90
    archived.lastPositionUpdatedAt = .now
    source.insert(archived)
    try source.save()
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    defer { try? FileManager.default.removeItem(at: archive) }

    let local = try ModelContext(inMemoryContainer())
    let localEntry = Entry(id: archived.id, title: "Local", body: "local body")
    localEntry.audioHash = "regenerated audio"
    localEntry.lastPosition = 10
    localEntry.lastPositionUpdatedAt = .now.addingTimeInterval(-3600)
    local.insert(localEntry)
    try local.save()
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: local)

    let entry = try #require(try local.fetch(FetchDescriptor<Entry>()).first)
    #expect(entry.lastPosition == 10)
}

/// Restoring other audio drops the local position measured in the old audio, and takes the backup's.
@MainActor
@Test func restoredAudioBringsItsOwnPosition() async throws {
    let fm = FileManager.default
    let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let audioBytes = Data("archived audio".utf8)
    let sourceAudio = documents.appending(path: "\(UUID().uuidString).m4a")
    try audioBytes.write(to: sourceAudio)
    var cleanup = [sourceAudio]
    defer { cleanup.forEach { try? fm.removeItem(at: $0) } }

    let source = try ModelContext(inMemoryContainer())
    let archived = Entry(title: "Archived", body: "archived body")
    archived.audioFileURL = sourceAudio
    archived.audioHash = FileHashing.sha256(data: audioBytes)
    archived.lastPosition = 90
    archived.lastPositionUpdatedAt = .now.addingTimeInterval(-3600)
    source.insert(archived)
    try source.save()
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    cleanup.append(archive)

    let local = try ModelContext(inMemoryContainer())
    let localEntry = Entry(
        id: archived.id, title: "Local", body: "local body", updatedAt: .now.addingTimeInterval(-7200))
    localEntry.audioHash = "old audio"
    localEntry.lastPosition = 10
    localEntry.lastPositionUpdatedAt = .now
    local.insert(localEntry)
    try local.save()
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: local)

    let entry = try #require(try local.fetch(FetchDescriptor<Entry>()).first)
    if let restoredAudio = entry.audioFileURL { cleanup.append(restoredAudio) }
    #expect(entry.audioHash == FileHashing.sha256(data: audioBytes))
    #expect(entry.lastPosition == 90)
}

/// A position cleared when sync replaced the audio keeps its date, so an older position cannot return.
@MainActor
@Test func clearedPositionKeepsItsDateThroughABackup() async throws {
    let resetDate = Date(timeIntervalSince1970: 1_800_000_000)
    let source = try ModelContext(inMemoryContainer())
    let entry = Entry(title: "Entry", body: "body")
    entry.lastPositionUpdatedAt = resetDate
    source.insert(entry)
    try source.save()
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    defer { try? FileManager.default.removeItem(at: archive) }

    let restored = try ModelContext(inMemoryContainer())
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: restored)

    let restoredEntry = try #require(try restored.fetch(FetchDescriptor<Entry>()).first)
    #expect(restoredEntry.lastPosition == nil)
    #expect(restoredEntry.lastPositionUpdatedAt == resetDate)
}

/// A position cleared for other audio does not date this entry's position.
@MainActor
@Test func positionClearedForOtherAudioIsIgnored() async throws {
    let source = try ModelContext(inMemoryContainer())
    let archived = Entry(title: "Archived", body: "archived body", updatedAt: .now.addingTimeInterval(-60))
    archived.audioHash = "archived audio"
    archived.lastPositionUpdatedAt = .now
    source.insert(archived)
    try source.save()
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    defer { try? FileManager.default.removeItem(at: archive) }

    let local = try ModelContext(inMemoryContainer())
    let localEntry = Entry(id: archived.id, title: "Local", body: "local body")
    localEntry.audioHash = "regenerated audio"
    local.insert(localEntry)
    try local.save()
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: local)

    let entry = try #require(try local.fetch(FetchDescriptor<Entry>()).first)
    #expect(entry.lastPositionUpdatedAt == nil)
}

/// Audio files whose hashes are not known yet are not taken for the same audio.
@MainActor
@Test func backupPositionForUnhashedAudioIsIgnored() async throws {
    let source = try ModelContext(inMemoryContainer())
    let archived = Entry(title: "Archived", body: "archived body", updatedAt: .now.addingTimeInterval(-60))
    archived.audioFileURL = URL.temporaryDirectory.appending(path: "missing-\(UUID().uuidString).m4a")
    archived.lastPosition = 90
    archived.lastPositionUpdatedAt = .now
    source.insert(archived)
    try source.save()
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    defer { try? FileManager.default.removeItem(at: archive) }

    let local = try ModelContext(inMemoryContainer())
    let localEntry = Entry(id: archived.id, title: "Local", body: "local body")
    localEntry.audioFileURL = URL.temporaryDirectory.appending(path: "local-\(UUID().uuidString).m4a")
    localEntry.lastPosition = 10
    localEntry.lastPositionUpdatedAt = .now.addingTimeInterval(-3600)
    local.insert(localEntry)
    try local.save()
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: local)

    let entry = try #require(try local.fetch(FetchDescriptor<Entry>()).first)
    #expect(entry.lastPosition == 10)
}

/// Audio restored from the backup carries the backup's position, even when its hash was unknown at export.
@MainActor
@Test func restoredAudioWithUnknownHashBringsItsPosition() async throws {
    let fm = FileManager.default
    let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let audioBytes = Data("same audio".utf8)
    let sourceAudio = documents.appending(path: "\(UUID().uuidString).m4a")
    try audioBytes.write(to: sourceAudio)
    var cleanup = [sourceAudio]
    defer { cleanup.forEach { try? fm.removeItem(at: $0) } }

    let source = try ModelContext(inMemoryContainer())
    let archived = Entry(title: "Archived", body: "archived body")
    archived.audioFileURL = sourceAudio
    archived.lastPosition = 90
    archived.lastPositionUpdatedAt = .now
    source.insert(archived)
    try source.save()
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    cleanup.append(archive)

    let local = try ModelContext(inMemoryContainer())
    let localEntry = Entry(
        id: archived.id, title: "Local", body: "local body", updatedAt: .now.addingTimeInterval(-7200))
    localEntry.audioHash = FileHashing.sha256(data: audioBytes)
    localEntry.lastPosition = 10
    localEntry.lastPositionUpdatedAt = .now.addingTimeInterval(-3600)
    local.insert(localEntry)
    try local.save()
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: local)

    let entry = try #require(try local.fetch(FetchDescriptor<Entry>()).first)
    if let restoredAudio = entry.audioFileURL { cleanup.append(restoredAudio) }
    #expect(entry.lastPosition == 90)
}

/// A new entry whose audio file was missing from the backup gets no seconds for that audio.
@MainActor
@Test func newEntryWithoutRestoredAudioGetsNoPositionForIt() async throws {
    let source = try ModelContext(inMemoryContainer())
    let archived = Entry(title: "Archived", body: "archived body")
    archived.audioFileURL = URL.temporaryDirectory.appending(path: "missing-\(UUID().uuidString).m4a")
    archived.audioHash = "missing audio"
    archived.lastPosition = 90
    archived.lastPositionUpdatedAt = .now
    source.insert(archived)
    try source.save()
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    defer { try? FileManager.default.removeItem(at: archive) }

    let restored = try ModelContext(inMemoryContainer())
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: restored)

    let entry = try #require(try restored.fetch(FetchDescriptor<Entry>()).first)
    #expect(entry.lastPosition == nil)
    #expect(entry.lastPositionUpdatedAt == nil)
}

func zipArchive(of dir: URL) throws -> URL {
    let archive = URL.temporaryDirectory.appending(path: "backup-\(UUID().uuidString).korobackup")
    var coordinatorError: NSError?
    var zipError: Error?
    NSFileCoordinator().coordinate(readingItemAt: dir, options: .forUploading, error: &coordinatorError) {
        do { try FileManager.default.copyItem(at: $0, to: archive) } catch { zipError = error }
    }
    if let error = coordinatorError ?? zipError { throw error }
    return archive
}

private func inMemoryContainer() throws -> ModelContainer {
    try ModelContainer(
        for: Folder.self, Entry.self, Tombstone.self, Note.self,
        configurations: ModelConfiguration(isStoredInMemoryOnly: true))
}
