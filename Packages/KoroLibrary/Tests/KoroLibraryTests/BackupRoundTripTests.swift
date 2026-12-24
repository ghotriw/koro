import Foundation
import SwiftData
import Testing

@testable import KoroLibrary

/// Files are written and read off the main actor; what comes back must match what went in.
@MainActor
@Test(.temporaryLibrary) func restoredBackupMatchesTheExportedLibrary() async throws {
    let fm = FileManager.default
    let documents = LibraryFiles.current.documents
    let audioBytes = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 13) })
    let sourceAudio = documents.appending(path: "\(UUID().uuidString).m4a")
    try audioBytes.write(to: sourceAudio)
    var cleanup = [sourceAudio]
    defer { cleanup.forEach { try? fm.removeItem(at: $0) } }

    let source = try ModelContext(inMemoryContainer())
    let folder = Folder(name: "Папка")
    let body = "Ünïcode 👋🏽 body\nsecond line"
    let entry = Entry(title: "Глава 1", body: body, folder: folder)
    entry.audioFileName = sourceAudio.lastPathComponent
    try entry.timeAudio(duration: 60, hash: FileHashing.sha256(data: audioBytes))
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
    let archive = try await BackupManager.writeArchive(prepared).url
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
@Test(.temporaryLibrary) func restoreLeavesNewerLocalEntriesAlone() async throws {
    let fm = FileManager.default
    let documents = LibraryFiles.current.documents
    let sourceAudio = documents.appending(path: "\(UUID().uuidString).m4a")
    try Data("archived audio".utf8).write(to: sourceAudio)
    var cleanup = [sourceAudio]
    defer { cleanup.forEach { try? fm.removeItem(at: $0) } }

    let source = try ModelContext(inMemoryContainer())
    let archived = Entry(title: "Archived", body: "archived body", updatedAt: .now.addingTimeInterval(-60))
    archived.audioFileName = sourceAudio.lastPathComponent
    try archived.timeAudio(hash: FileHashing.sha256(url: sourceAudio))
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

/// What cannot be read whole is refused whole: a record Koro would not write says the file was changed or damaged.
@MainActor
@Test(.temporaryLibrary, arguments: ["an entry twice", "no title", "no JSON", "no text", "a missing file"])
func aManifestThatKoroWouldNotWriteChangesNothing(fault: String) async throws {
    let fm = FileManager.default
    let dir = URL.temporaryDirectory.appending(path: "bad-\(UUID().uuidString)")
    try fm.createDirectory(at: dir.appending(path: "texts"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    try Data("body".utf8).write(to: dir.appending(path: "texts/body.txt"))
    var item = BackupManifest.EntryItem(
        record: EntryRecord(Entry(title: "Title", body: "body")), textFile: "body.txt")
    if fault == "no text" { item.textFile = nil }
    if fault == "a missing file" { item.tokensFile = "tokens.json" }
    let whole = BackupManifest(
        folders: [.init(record: FolderRecord(Folder(name: "Folder")))],
        entries: fault == "an entry twice" ? [item, item] : [item])
    var data = try whole.encoded()
    if fault == "no title" {
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(text.contains(#""title""#))
        data = Data(text.replacing(#""title""#, with: #""other""#).utf8)
    } else if fault == "no JSON" {
        data = data.dropLast(10)
    }
    try data.write(to: dir.appending(path: "manifest.json"))
    let archive = try zipArchive(of: dir)
    defer { try? fm.removeItem(at: archive) }

    let context = try ModelContext(inMemoryContainer())
    await #expect(throws: NSError.self) {
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: context)
    }
    #expect(try context.fetch(FetchDescriptor<Entry>()).isEmpty && context.fetch(FetchDescriptor<Folder>()).isEmpty)
}

/// A position carries its own date through a backup, so the next sync compares it fairly.
@MainActor
@Test(.temporaryLibrary) func restoredPositionKeepsItsDate() async throws {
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
@Test(.temporaryLibrary) func newerBackupPositionAppliesWhenTheLocalEntryIsNewer() async throws {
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
@Test(.temporaryLibrary) func olderBackupPositionDoesNotReplaceANewerLocalOne() async throws {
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

/// A position without a date counts as of the entry's date, and only when the entry itself is restored.
@MainActor
@Test(.temporaryLibrary) func anUndatedBackupPositionTakesTheEntryDate() async throws {
    let source = try ModelContext(inMemoryContainer())
    let ids = [UUID(), UUID()]
    for id in ids {
        let entry = Entry(id: id, title: "Entry", body: "body", updatedAt: Date(timeIntervalSince1970: 1000))
        entry.lastPosition = 30
        source.insert(entry)
    }
    try source.save()
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    defer { try? FileManager.default.removeItem(at: archive) }

    let context = try ModelContext(inMemoryContainer())
    let kept = Entry(id: ids[1], title: "Kept", body: "local", updatedAt: Date(timeIntervalSince1970: 2000))
    kept.lastPosition = 5
    context.insert(kept)
    try context.save()
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: context)

    let entries = Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<Entry>()).map { ($0.id, $0) })
    let restored = try #require(entries[ids[0]])
    #expect(restored.lastPosition == 30)
    #expect(restored.lastPositionUpdatedAt == Date(timeIntervalSince1970: 1000))
    #expect(kept.lastPosition == 5)
}

/// Seconds measured in other audio never move to this entry's audio.
@MainActor
@Test(.temporaryLibrary) func backupPositionForOtherAudioIsIgnored() async throws {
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
@Test(.temporaryLibrary) func restoredAudioBringsItsOwnPosition() async throws {
    let fm = FileManager.default
    let documents = LibraryFiles.current.documents
    let audioBytes = Data("archived audio".utf8)
    let sourceAudio = documents.appending(path: "\(UUID().uuidString).m4a")
    try audioBytes.write(to: sourceAudio)
    var cleanup = [sourceAudio]
    defer { cleanup.forEach { try? fm.removeItem(at: $0) } }

    let source = try ModelContext(inMemoryContainer())
    let archived = Entry(title: "Archived", body: "archived body")
    archived.audioFileName = sourceAudio.lastPathComponent
    try archived.timeAudio(duration: 100, hash: FileHashing.sha256(data: audioBytes))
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
    localEntry.audioOrigin = SpeechInput.origin(
        textIdentity: localEntry.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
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
@Test(.temporaryLibrary) func clearedPositionKeepsItsDateThroughABackup() async throws {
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
@Test(.temporaryLibrary) func positionClearedForOtherAudioIsIgnored() async throws {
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

/// A new entry whose audio file was missing from the backup gets no seconds for that audio.
@MainActor
@Test(.temporaryLibrary) func newEntryWithoutRestoredAudioGetsNoPositionForIt() async throws {
    let source = try ModelContext(inMemoryContainer())
    let archived = Entry(title: "Archived", body: "archived body")
    archived.audioFileName = "missing-\(UUID().uuidString).m4a"
    try archived.timeAudio(duration: 100, hash: "missing audio")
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

/// Restore refuses an archive with a file missing, so such an archive must never be handed out.
@MainActor
@Test(.temporaryLibrary) func aBackupThatCannotWriteAFileFails() async throws {
    let source = try ModelContext(inMemoryContainer())
    source.insert(Entry(title: "Entry", body: "text"))
    try source.save()
    let prepared = try BackupManager.shared.prepareBackup(modelContext: source)
    try FileManager.default.removeItem(at: prepared.stagingDir.appending(path: "texts"))
    await #expect(throws: (any Error).self) { try await BackupManager.writeArchive(prepared) }
    #expect(!FileManager.default.fileExists(atPath: prepared.stagingDir.path))
}

/// Erasing the library cancels a restore: nothing of it may reach the library or its files.
@MainActor
@Test(.temporaryLibrary) func aCancelledRestoreChangesNothing() async throws {
    func library() throws -> ModelContext {
        ModelContext(
            try ModelContainer(
                for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    }
    let source = try library()
    let entry = Entry(title: "Entry", body: "text")
    entry.recordBodyIdentity()
    source.insert(entry)
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    defer { try? FileManager.default.removeItem(at: archive) }
    let target = try library()
    let restoring = Task { try await BackupManager.shared.restoreBackup(from: archive, modelContext: target) }
    await Task.yield()
    restoring.cancel()
    await #expect(throws: CancellationError.self) { try await restoring.value }
    #expect(try target.fetch(FetchDescriptor<Entry>()).isEmpty)
}

/// Sync compares versions before dates: a restored record must not lose to what was published before its last edit.
@MainActor
@Test(.temporaryLibrary) func aRestoredRecordKeepsItsVersionAndOneTakenOverALocalCopyOutranksIt() async throws {
    func library() throws -> ModelContext {
        ModelContext(
            try ModelContainer(
                for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    }
    func fill(_ context: ModelContext, _ ids: [UUID], version: Int64, date: Date) throws {
        let folder = Folder(id: ids[0], name: "v\(version)", createdAt: date, updatedAt: date)
        let entry = Entry(id: ids[1], title: "v\(version)", body: "text", createdAt: date, updatedAt: date)
        entry.recordBodyIdentity()
        (folder.version, folder.observedVersion) = (version, version + 1)
        (entry.version, entry.observedVersion) = (version, version + 1)
        context.insert(folder)
        context.insert(entry)
        try context.save()
    }
    let ids = [UUID(), UUID()]
    let source = try library()
    try fill(source, ids, version: 11, date: Date(timeIntervalSince1970: 200))
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    defer { try? FileManager.default.removeItem(at: archive) }

    let empty = try library()
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: empty)
    let older = try library()
    try fill(older, ids, version: 20, date: Date(timeIntervalSince1970: 100))
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: older)
    // Deleted elsewhere while a screen shows them: the deletion waits.
    let held = try library()
    try fill(held, ids, version: 20, date: Date(timeIntervalSince1970: 100))
    for folder in try held.fetch(FetchDescriptor<Folder>()) { folder.observedVersion = 30 }
    for entry in try held.fetch(FetchDescriptor<Entry>()) { entry.observedVersion = 30 }
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: held)
    let deleted = try library()
    for (id, type) in zip(ids, ["folder", "entry"]) {
        deleted.insert(Tombstone(id: id, entityType: type, version: 5))
    }
    try deleted.save()
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: deleted)

    for (context, version, observed) in [(empty, 11, 12), (older, 22, 22), (held, 31, 31), (deleted, 12, 12)]
        as [(ModelContext, Int64, Int64)]
    {
        let folder = try #require(try context.fetch(FetchDescriptor<Folder>()).first)
        let entry = try #require(try context.fetch(FetchDescriptor<Entry>()).first)
        #expect(folder.name == "v11" && folder.version == version && folder.observedVersion == observed)
        #expect(entry.title == "v11" && entry.version == version && entry.observedVersion == observed)
    }
    #expect(try deleted.fetch(FetchDescriptor<Tombstone>()).isEmpty)
}

@MainActor
@Test(.temporaryLibrary, arguments: [NSNumber(value: Int64.max), NSNumber(value: Int64(1) << 53), NSNumber(value: -1)])
func aBackupWithAnImpossibleVersionIsRefused(version: NSNumber) async throws {
    func library() throws -> ModelContext {
        ModelContext(
            try ModelContainer(
                for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    }
    let source = try library()
    let entry = Entry(title: "Entry", body: "text")
    entry.recordBodyIdentity()
    entry.version = version.int64Value
    source.insert(entry)
    try source.save()
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    defer { try? FileManager.default.removeItem(at: archive) }
    let target = try library()
    let error = await #expect(throws: NSError.self) {
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: target)
    }
    #expect(error?.localizedDescription.contains("impossible version") == true)
    #expect(try target.fetch(FetchDescriptor<Entry>()).isEmpty)
}

/// Dates must come back exactly: a record later than the one it was saved from would be taken as newer.
@MainActor
@Test(.temporaryLibrary) func restoringOverTheSameLibraryChangesNothing() async throws {
    let context = ModelContext(
        try ModelContainer(
            for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    // Saved as seconds since 1970, about one of four such dates would come back later.
    for index in 0..<40 {
        let date = Date(timeIntervalSinceReferenceDate: 820_000_000 + Double(index) * 1_234.567_890_123)
        let folder = Folder(name: "Folder", updatedAt: date)
        let entry = Entry(title: "Entry", body: "alpha beta", updatedAt: date)
        entry.recordBodyIdentity()
        let note = Note(
            entryId: entry.id, quote: "alpha", range: NSRange(location: 0, length: 5), updatedAt: date)
        for record in [folder, entry, note] as [any Versionable] { record.version = 3 }
        context.insert(folder)
        context.insert(entry)
        context.insert(note)
    }
    try context.save()
    let dates = try context.fetch(FetchDescriptor<Entry>()).map(\.updatedAt)
    #expect(dates.contains { Date(timeIntervalSince1970: $0.timeIntervalSince1970) > $0 })
    let archive = try await BackupManager.shared.createBackup(modelContext: context)
    defer { try? FileManager.default.removeItem(at: archive) }
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: context)
    #expect(try context.fetch(FetchDescriptor<Folder>()).allSatisfy { $0.version == 3 })
    #expect(try context.fetch(FetchDescriptor<Entry>()).allSatisfy { $0.version == 3 })
    #expect(try context.fetch(FetchDescriptor<Note>()).allSatisfy { $0.version == 3 })
}

/// The backup was made while the cover was on its way.
@MainActor
@Test(.temporaryLibrary) func aCoverThatHadNotComeIsStillAwaitedAfterARestore() async throws {
    func library() throws -> ModelContext {
        ModelContext(
            try ModelContainer(
                for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    }
    let source = try library()
    let folder = Folder(name: "Folder", updatedAt: Date(timeIntervalSince1970: 200))
    folder.awaitedCoverHash = "cover"
    source.insert(folder)
    try source.save()
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    defer { try? FileManager.default.removeItem(at: archive) }

    let empty = try library()
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: empty)
    let restored = try #require(try empty.fetch(FetchDescriptor<Folder>()).first)
    #expect(restored.awaitedCoverHash == "cover" && restored.coverHash == nil)

    // One that came here meanwhile stays.
    let older = try library()
    let local = Folder(id: folder.id, name: "Old", updatedAt: Date(timeIntervalSince1970: 100))
    (local.coverImageName, local.coverHash) = ("here.jpg", "cover")
    older.insert(local)
    try older.save()
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: older)
    #expect(local.name == "Folder" && local.coverImageName == "here.jpg" && local.coverHash == "cover")
    #expect(local.awaitedCoverHash == nil)
}

/// A restore refuses a backup with audio that is not what its record says, so a damaged file must not get into one.
@MainActor
@Test(.temporaryLibrary) func aDamagedAudioFileIsLeftOutOfTheBackupAndTheRestIsRestored() async throws {
    func library() throws -> ModelContext {
        ModelContext(
            try ModelContainer(
                for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    }
    let source = try library()
    var files: [URL] = []
    defer { for file in files { try? FileManager.default.removeItem(at: file) } }
    for title in ["Whole", "Damaged"] {
        let entry = Entry(title: title, body: "alpha beta")
        entry.recordBodyIdentity()
        let file = LibraryFiles.current.documents.appending(path: "\(UUID().uuidString).m4a")
        try Data(title.utf8).write(to: file)
        files.append(file)
        entry.audioFileName = file.lastPathComponent
        entry.localAudioState = .available
        try entry.timeAudio(hash: FileHashing.sha256(string: title))
        source.insert(entry)
    }
    try source.save()
    try Data("Dam".utf8).write(to: files[1])
    var leftOut: [String] = []
    let archive = try await BackupManager.shared.createBackup(modelContext: source) { leftOut = $0 }
    defer { try? FileManager.default.removeItem(at: archive) }
    #expect(leftOut == ["Damaged"])

    let target = try library()
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: target)
    let entries = try target.fetch(FetchDescriptor<Entry>())
    files += entries.compactMap { $0.audioFileURL }
    let states = Dictionary(uniqueKeysWithValues: entries.map { ($0.title, $0.localAudioState) })
    #expect(states == ["Whole": .available, "Damaged": .missing])
    #expect(entries.first { $0.title == "Damaged" }?.audioHash == FileHashing.sha256(string: "Damaged"))
}

/// The backup is newer and has the same audio without its file, which is here.
@MainActor
@Test(.temporaryLibrary) func aBackupWithoutTheAudioFileKeepsTheOneHere() async throws {
    func library() throws -> ModelContext {
        ModelContext(
            try ModelContainer(
                for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    }
    let bytes = UUID().uuidString
    let file = LibraryFiles.current.documents.appending(path: "\(UUID().uuidString).m4a")
    try Data(bytes.utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    func addEntry(id: UUID, title: String, updatedAt: Date, file: URL?, to context: ModelContext) throws -> Entry {
        let entry = Entry(id: id, title: title, body: "alpha beta", updatedAt: updatedAt)
        entry.audioFileName = file?.lastPathComponent
        try entry.timeAudio(hash: FileHashing.sha256(string: bytes))
        entry.audioOrigin = .userFile(name: "a.mp3")
        context.insert(entry)
        try context.save()
        return entry
    }
    let (source, target, id) = (try library(), try library(), UUID())
    _ = try addEntry(id: id, title: "Newer", updatedAt: Date(timeIntervalSince1970: 200), file: nil, to: source)
    let entry = try addEntry(
        id: id, title: "Older", updatedAt: Date(timeIntervalSince1970: 100), file: file, to: target)
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    defer { try? FileManager.default.removeItem(at: archive) }

    try await BackupManager.shared.restoreBackup(from: archive, modelContext: target)
    #expect(entry.title == "Newer" && entry.localAudioState == .available && entry.timingsAreCurrent)
    #expect(entry.audioFileURL?.lastPathComponent == file.lastPathComponent)
    #expect(try String(contentsOf: file, encoding: .utf8) == bytes)
}

@MainActor
@Test(.temporaryLibrary) func aNoteDeletedHereComesBackAndOutranksItsDeletion() async throws {
    let context = ModelContext(
        try ModelContainer(
            for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    let entry = Entry(title: "Entry", body: "alpha beta")
    entry.recordBodyIdentity()
    let note = Note(entryId: entry.id, quote: "beta", comment: "Kept", range: NSRange(location: 6, length: 4))
    note.version = 4
    context.insert(entry)
    context.insert(note)
    try context.save()
    let archive = try await BackupManager.shared.createBackup(modelContext: context)
    defer { try? FileManager.default.removeItem(at: archive) }
    try DeletionService.delete(note, in: context)
    let deletion = try #require(try context.fetch(FetchDescriptor<Tombstone>()).first).version

    try await BackupManager.shared.restoreBackup(from: archive, modelContext: context)
    let restored = try #require(try context.fetch(FetchDescriptor<Note>()).first)
    #expect(restored.comment == "Kept" && restored.range == NSRange(location: 6, length: 4))
    #expect(restored.version > deletion)
    #expect(try context.fetch(FetchDescriptor<Tombstone>()).isEmpty)
}

/// A chapter that waited for its audio during a sync has the earliest date there is.
@MainActor
@Test(.temporaryLibrary) func anEntryWithTheEarliestDateIsRestored() async throws {
    let source = try ModelContext(inMemoryContainer())
    source.insert(Entry(title: "Entry", body: "text", updatedAt: .distantPast))
    try source.save()
    let archive = try await BackupManager.shared.createBackup(modelContext: source)
    defer { try? FileManager.default.removeItem(at: archive) }
    let restored = try ModelContext(inMemoryContainer())
    try await BackupManager.shared.restoreBackup(from: archive, modelContext: restored)
    #expect(try restored.fetch(FetchDescriptor<Entry>()).map(\.body) == ["text"])
}
