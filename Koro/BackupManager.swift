import Foundation
import SwiftData
import UniformTypeIdentifiers

extension UTType {
    static var korobackup: UTType {
        UTType(exportedAs: "com.ghotriw.koro.backup", conformingTo: .zip)
    }
}

@MainActor
class BackupManager {
    static let shared = BackupManager()

    private init() {}

    /// A file of the archive, by its path inside it. Collected on the main actor, written off it.
    fileprivate nonisolated struct ArchiveFile: Sendable {
        let data: Data
        let path: String
    }

    /// An entry's audio in the staged archive and the hash it must have.
    fileprivate nonisolated struct ArchivedAudio: Sendable {
        let entryID: UUID
        let title: String
        let path: String
        let hash: String
    }

    /// A staged archive: audio and covers already snapshotted into `stagingDir`, the rest still in memory.
    nonisolated struct PreparedBackup: Sendable {
        let stagingDir: URL
        fileprivate let manifest: BackupManifest
        fileprivate let files: [ArchiveFile]
        fileprivate let audio: [ArchivedAudio]
        fileprivate let name: String
    }

    /// Reads the library and snapshots its files on the main actor; writing and zipping run off it.
    /// - Parameter leftOut: told the titles of entries whose audio file is damaged. The rest is in the backup, and a
    ///   restore takes such audio for missing; with the file in it, the whole backup would be refused.
    func createBackup(
        modelContext: ModelContext, books: BookStorage = BookStorage(), leftOut: ([String]) -> Void = { _ in }
    ) async throws -> URL {
        let (url, damaged) = try await Self.writeArchive(prepareBackup(modelContext: modelContext, books: books))
        if !damaged.isEmpty { leftOut(damaged) }
        return url
    }

    /// Runs without suspending, so the snapshots match the library it reads: a sync may replace audio or a
    /// cover as soon as the main actor is free.
    func prepareBackup(modelContext: ModelContext, books: BookStorage = BookStorage()) throws -> PreparedBackup {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            return try prepareBackup(modelContext: modelContext, books: books, in: tempDir)
        } catch {
            try? fm.removeItem(at: tempDir)
            throw error
        }
    }

    private func prepareBackup(modelContext: ModelContext, books: BookStorage, in tempDir: URL) throws
        -> PreparedBackup
    {
        let fm = FileManager.default
        for dir in ["audio", "covers", "texts", "tokens", "documents", "books"] {
            try fm.createDirectory(at: tempDir.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        var files: [ArchiveFile] = []
        var audio: [ArchivedAudio] = []

        /// The archive must hold the bytes that match its manifest. Instant unless neither a clone nor a link works.
        func addSnapshot(of source: URL, at path: String) -> Bool {
            let destination = tempDir.appendingPathComponent(path)
            if (try? FileSnapshot.make(of: source, at: destination)) != nil { return true }
            return (try? fm.copyItem(at: source, to: destination)) != nil
        }

        let folderDescriptor = FetchDescriptor<Folder>()
        let folders = try modelContext.fetch(folderDescriptor)

        let entryDescriptor = FetchDescriptor<Entry>()
        let entries = try modelContext.fetch(entryDescriptor)

        var manifest = BackupManifest()

        let documentsURL = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]

        for folder in folders {
            var item = BackupManifest.FolderItem(
                record: FolderRecord(folder), awaitsCover: folder.awaitedCoverHash != nil)

            // A book is saved whole: its data, every resource and, when this device has it, the source file.
            if folder.hasImportedBook {
                guard let hash = folder.bookDataHash, let payload = try folder.bookDataPayload() else {
                    throw NSError(
                        domain: "Backup", code: 6,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "The book \"\(folder.name)\" has no data to save. Nothing was backed up."
                        ])
                }
                let data = try payload.encoded()
                guard FileHashing.sha256(data: data) == hash else {
                    throw NSError(
                        domain: "Backup", code: 6,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "The data of the book \"\(folder.name)\" does not match its hash. Nothing was backed up."
                        ])
                }
                let directory = "books/\(folder.id.uuidString)"
                try fm.createDirectory(
                    at: tempDir.appendingPathComponent("\(directory)/resources"), withIntermediateDirectories: true)
                files.append(ArchiveFile(data: data, path: "\(directory)/data.json"))
                var saved: Set<String> = []
                for resource in payload.resources where saved.insert(resource.hash).inserted {
                    // A resource this device lacks stays out; restore then refuses the book rather than half of it.
                    guard let url = books.file(named: resource.hash, of: folder.id) else {
                        throw NSError(
                            domain: "Backup", code: 6,
                            userInfo: [
                                NSLocalizedDescriptionKey:
                                    "A file of the book \"\(folder.name)\" is missing on this device. Nothing was backed up."
                            ])
                    }
                    guard addSnapshot(of: url, at: "\(directory)/resources/\(resource.hash)") else {
                        throw NSError(
                            domain: "Backup", code: 6,
                            userInfo: [
                                NSLocalizedDescriptionKey: "A file of the book \"\(folder.name)\" could not be saved."
                            ])
                    }
                }
                if let name = folder.bookManifest?.sourceFileName, let url = books.file(named: name, of: folder.id),
                    addSnapshot(of: url, at: "\(directory)/source")
                {
                    item.hasBookSource = true
                }
            }

            if let coverName = folder.coverImageName {
                if let coverURL = CoverImageManager.shared.getURL(for: coverName), fm.fileExists(atPath: coverURL.path)
                {
                    let ext = coverURL.pathExtension
                    let newName = "\(folder.id.uuidString).\(ext)"
                    if addSnapshot(of: coverURL, at: "covers/\(newName)") {
                        item.coverFile = newName
                    }
                }
            }

            manifest.folders.append(item)
        }

        for entry in entries {
            var item = BackupManifest.EntryItem(record: EntryRecord(entry))

            if entry.contentKind == .document {
                // The document, verified against `documentHash` on restore. An entry without one is not a chapter.
                guard let document = entry.content?.document else {
                    throw NSError(
                        domain: "Backup", code: 6,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "The chapter \"\(entry.title)\" has no document to save. Nothing was backed up."
                        ])
                }
                let documentName = "\(entry.id.uuidString).json"
                files.append(ArchiveFile(data: document, path: "documents/\(documentName)"))
                item.documentFile = documentName
            } else {
                let textName = "\(entry.id.uuidString).txt"
                files.append(ArchiveFile(data: Data(entry.body.utf8), path: "texts/\(textName)"))
                item.textFile = textName
            }

            if let tokens = entry.tokens {
                let tokenName = "\(entry.id.uuidString)_tokens.json"
                files.append(ArchiveFile(data: tokens, path: "tokens/\(tokenName)"))
                item.tokensFile = tokenName
            }

            // The record names the audio even when its file does not come along (freed, or not here), so a restore can tell
            // a chapter that had audio from one that never did.
            if let audioURL = entry.audioFileURL {
                let currentAudioURL = documentsURL.appendingPathComponent(audioURL.lastPathComponent)
                if fm.fileExists(atPath: currentAudioURL.path) {
                    let ext = currentAudioURL.pathExtension
                    let newName = "\(entry.id.uuidString).\(ext)"
                    if addSnapshot(of: currentAudioURL, at: "audio/\(newName)") {
                        item.audioFile = newName
                        if let hash = entry.audioHash {
                            audio.append(
                                ArchivedAudio(
                                    entryID: entry.id, title: entry.title, path: "audio/\(newName)", hash: hash))
                        }
                    }
                }
            }

            manifest.entries.append(item)
        }

        manifest.notes = try modelContext.fetch(FetchDescriptor<Note>()).map { NoteRecord($0) }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm"
        let dateString = formatter.string(from: Date())
        return PreparedBackup(
            stagingDir: tempDir, manifest: manifest, files: files, audio: audio,
            name: "KoroBackup_\(dateString).korobackup")
    }

    /// Writes and zips a prepared backup, then removes its staging directory.
    @concurrent
    nonisolated static func writeArchive(_ backup: PreparedBackup) async throws -> (url: URL, damagedAudio: [String]) {
        let fm = FileManager.default
        let tempDir = backup.stagingDir
        defer { try? fm.removeItem(at: tempDir) }
        let damaged = backup.audio.filter {
            (try? FileHashing.sha256(url: tempDir.appendingPathComponent($0.path))) != $0.hash
        }
        for audio in damaged { try fm.removeItem(at: tempDir.appendingPathComponent(audio.path)) }
        // Their hashes stay.
        var manifest = backup.manifest
        let damagedIDs = Set(damaged.map(\.entryID))
        for index in manifest.entries.indices where damagedIDs.contains(manifest.entries[index].id) {
            manifest.entries[index].audioFile = nil
        }
        try manifest.encoded().write(to: tempDir.appendingPathComponent("manifest.json"))
        // Restore refuses an archive with a file missing, so one that cannot be written fails the backup.
        for file in backup.files {
            try file.data.write(to: tempDir.appendingPathComponent(file.path))
        }

        // Exports from two windows can run at once and share the minute-precision name.
        let outputDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let finalZipURL = outputDir.appendingPathComponent(backup.name)

        let coordinator = NSFileCoordinator()
        var coordinatorError: NSError?
        var resultingURL: URL?

        coordinator.coordinate(readingItemAt: tempDir, options: .forUploading, error: &coordinatorError) { zipURL in
            do {
                try fm.copyItem(at: zipURL, to: finalZipURL)
                resultingURL = finalZipURL
            } catch {
                print("Failed to copy zip: \(error)")
            }
        }

        if let error = coordinatorError { throw error }
        guard let finalResult = resultingURL else {
            throw NSError(domain: "Backup", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create archive"])
        }

        return (finalResult, damaged.map(\.title))
    }

    /// Restores a backup into the library, whole or not at all. Reading, checking and copying run off the main actor; the
    /// merge runs on it without suspending. Pending changes are saved before the merge, so one that fails is rolled back
    /// whole and nothing else is.
    func restoreBackup(
        from archiveURL: URL, modelContext: ModelContext, books: BookStorage = BookStorage(),
        save: (ModelContext) throws -> Void = { try $0.save() }
    ) async throws {
        let scoped = archiveURL.startAccessingSecurityScopedResource()
        defer { if scoped { archiveURL.stopAccessingSecurityScopedResource() } }

        let archive = try await BackupArchive.read(archiveURL)
        defer { Task { await BackupStaging.remove([archive.directory]) } }
        let staging = BackupStaging(books: books)
        var isStored = false
        defer { staging.finish(isStored: isStored) }
        try await staging.prepare(archive, for: modelContext)

        // Nothing is changed yet, and from here on nothing suspends. Erasing the library cancels a restore.
        try Task.checkCancellation()
        try LibraryTransaction.run(in: modelContext, changingAudioOf: staging.entries, save: save) {
            var merge = try BackupMerge(archive, staging: staging, into: modelContext, within: $0)
            try merge.run()
        }
        isStored = true
    }
}
