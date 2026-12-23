import BookImport
import Foundation
import SwiftData
import UniformTypeIdentifiers
import ZIPFoundation

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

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

    /// An unzipped archive and its manifest.
    private nonisolated struct UnpackedBackup: Sendable {
        let tempDir: URL
        let contentDir: URL
        let manifest: Data
    }

    /// Where an entry's files sit in the unzipped archive.
    private nonisolated struct ArchivedAssets: Sendable {
        /// A Markdown entry's text, or a document entry's document.
        let text: URL?
        let document: URL?
        let tokens: URL?
        let audio: URL?
    }

    /// An entry's files, read from the archive; its audio copied into Documents, hashed and measured.
    private nonisolated struct LoadedAssets: Sendable {
        let body: String
        /// A chapter's document, verified before anything changed.
        let document: Data?
        let tokens: Data?
        let audio: ImportedAudio?
    }

    private nonisolated struct ImportedAudio: Sendable {
        let url: URL
        let hash: String
        let size: Int64?
    }

    @concurrent
    private nonisolated static func unpack(_ archiveURL: URL) async throws -> UnpackedBackup {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
            try fm.unzipItem(at: archiveURL, to: tempDir)

            var contentDir = tempDir
            let items = try fm.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            if items.count == 1, items[0].hasDirectoryPath {
                contentDir = items[0]
            }

            let manifestURL = contentDir.appendingPathComponent("manifest.json")
            guard fm.fileExists(atPath: manifestURL.path) else {
                throw NSError(
                    domain: "Backup", code: 2, userInfo: [NSLocalizedDescriptionKey: "Manifest not found in archive"])
            }
            return UnpackedBackup(tempDir: tempDir, contentDir: contentDir, manifest: try Data(contentsOf: manifestURL))
        } catch {
            try? fm.removeItem(at: tempDir)
            throw error
        }
    }

    /// A book of the backup and the chapters it lists, as plain values to check away from the main actor.
    private nonisolated struct BookCheck: Sendable {
        let folderID: UUID
        let dataHash: String
    }

    private nonisolated struct ChapterCheck: Sendable {
        let id: UUID
        let folderID: UUID?
        let file: String?
        let hash: String?
    }

    private nonisolated struct TimingsCheck: Sendable {
        let title: String
        let body: String
        let document: Data?
        let tokens: Data?
        let audioHash: String
        let tokensAudioHash: String?
        let identity: TextIdentity?
    }

    /// Audio is restored only with the word timings of its text, like audio from any other source.
    @concurrent
    private nonisolated static func verifyTimings(_ checks: [TimingsCheck]) async throws {
        for check in checks {
            do {
                let projection =
                    try check.document.map { try DocumentCodec.decode($0).projection() }
                    ?? MarkdownProjection.make(body: check.body)
                guard check.tokensAudioHash == check.audioHash else { throw AudioLibrary.UnusableTimings.noWords }
                try AudioLibrary.requireUsable(
                    check.tokens, identity: check.identity, for: AudioLibrary.TimedText(projection))
            } catch {
                throw refusal("the audio of \"\(check.title)\" has no word timings that fit its text.")
            }
        }
    }

    private nonisolated static func refusal(_ what: String) -> NSError {
        NSError(
            domain: "Backup", code: 5,
            userInfo: [NSLocalizedDescriptionKey: "This backup cannot be restored: \(what) Nothing was changed."])
    }

    /// Checks every chapter document and every book's data and resources against their hashes. A book that does not
    /// check out, or lacks a chapter its contents name, refuses the whole backup: a book is restored whole or not
    /// at all. Returns the books' verified data.
    @concurrent
    private nonisolated static func verifyBooks(
        _ books: [BookCheck], chapters: [ChapterCheck], in contentDir: URL
    ) async throws -> [UUID: BookDataPayload] {
        let fm = FileManager.default
        func verified(_ url: URL, _ hash: String) -> Bool {
            fm.fileExists(atPath: url.path) && (try? FileHashing.sha256(url: url)) == hash
        }
        for chapter in chapters {
            guard let name = chapter.file, let hash = chapter.hash,
                verified(try ImportArchive.file(name, in: contentDir, folder: "documents"), hash)
            else { throw refusal("a chapter document is missing or does not match its hash.") }
        }
        var payloads: [UUID: BookDataPayload] = [:]
        for book in books {
            let id = book.folderID.uuidString
            let dataFile = try ImportArchive.file("\(id)/data.json", in: contentDir, folder: "books")
            guard let data = try? Data(contentsOf: dataFile),
                let payload = try? BookDataPayload.decode(data, expectedHash: book.dataHash),
                payload.resourceHashesAreFileNames
            else { throw refusal("the data of a book is missing or does not match its hash.") }
            for hash in Set(payload.resources.map(\.hash)) {
                guard verified(try ImportArchive.file(hash, in: contentDir, folder: "books/\(id)/resources"), hash)
                else { throw refusal("a file of a book is missing or does not match its hash.") }
            }
            let present = Set(chapters.filter { $0.folderID == book.folderID }.map(\.id))
            guard payload.chapterIDs.isSubset(of: present) else {
                throw refusal("a book lacks a chapter its contents name.")
            }
            payloads[book.folderID] = payload
        }
        return payloads
    }

    @concurrent
    private nonisolated static func stageBookFiles(
        _ plan: [UUID: [String: URL]], in storage: BookStorage
    ) async throws -> [UUID: [URL]] {
        var made: [UUID: [URL]] = [:]
        do {
            for (id, files) in plan { made[id] = try storage.stage(files, of: id) }
        } catch {
            for (id, urls) in made { storage.unstage(urls, of: id) }
            throw error
        }
        return made
    }

    /// Reads the files of the entries the backup will update, and copies their audio into Documents.
    /// An entry whose text cannot be read is left out, as before. Audio that cannot be copied (a full disk)
    /// fails the restore before the library is touched: the entry would otherwise keep audio that does not
    /// match its new text and tokens, and as the newer copy it would never be restored again.
    @concurrent
    private nonisolated static func loadAssets(_ archived: [UUID: ArchivedAssets]) async throws -> [UUID: LoadedAssets]
    {
        let fm = FileManager.default
        let documentsURL = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var loaded: [UUID: LoadedAssets] = [:]
        var copied: [URL] = []
        do {
            for (id, assets) in archived {
                var document: Data?
                var body = ""
                if let file = assets.document {
                    document = try Data(contentsOf: file)
                } else if let text = assets.text, let read = try? String(contentsOf: text, encoding: .utf8) {
                    body = read
                } else {
                    continue
                }
                var audio: ImportedAudio?
                if let source = assets.audio {
                    let destURL = documentsURL.appendingPathComponent("\(UUID().uuidString).\(source.pathExtension)")
                    try fm.copyItem(at: source, to: destURL)
                    copied.append(destURL)
                    audio = ImportedAudio(
                        url: destURL,
                        hash: try FileHashing.sha256(url: destURL),
                        size: (try? fm.attributesOfItem(atPath: destURL.path))?[.size] as? Int64)
                }
                loaded[id] = LoadedAssets(
                    body: body, document: document, tokens: assets.tokens.flatMap { try? Data(contentsOf: $0) },
                    audio: audio)
            }
        } catch {
            for url in copied {
                try? fm.removeItem(at: url)
            }
            throw error
        }
        return loaded
    }

    /// Applies the backup's position where it is newer than the local one, as sync does: by the position's own
    /// date, whether or not the entry itself is restored. The text offset applies to the same text. Seconds
    /// apply only to the audio they were measured in: `restoredHash` says the entry's audio comes from this
    /// backup; otherwise the backup's audio hash must match the local one. A position cleared here or there
    /// (a date without seconds) carries its date to an entry without a position.
    /// Seconds without a date count as of the entry's date, and only when the entry itself is newer than the local one.
    private static func mergeRestoredPosition(
        from record: EntryRecord, recordIsNewer: Bool, restoredHash: String?, into entry: Entry
    ) {
        var saved = ReadingPosition(
            textOffset: record.textOffset, textOffsetUpdatedAt: record.textOffsetUpdatedAt,
            textProjectionVersion: record.textOffsetProjectionVersion, textHash: record.textOffsetTextHash)
        // The offset applies to the text identity it was made in.
        let takesText = saved.fits(entry.textIdentity)
        let hasSameAudio = record.audioHash == entry.audioHash

        if restoredHash != nil || hasSameAudio {
            if let seconds = record.lastPosition {
                saved.seconds = seconds
                saved.secondsUpdatedAt = record.lastPositionUpdatedAt ?? (recordIsNewer ? record.updatedAt : nil)
                saved.audioHash = restoredHash ?? entry.audioHash
            } else if let savedDate = record.lastPositionUpdatedAt, entry.lastPosition == nil,
                savedDate > (entry.lastPositionUpdatedAt ?? .distantPast)
            {
                entry.lastPositionUpdatedAt = savedDate
            }
        }
        // The hash of the audio about to be installed, when the backup brings it.
        entry.position.merge(saved, takesText: takesText, audioHash: restoredHash ?? entry.audioHash)
        // Without audio from the backup, the entry's own audio and timings are in place to read the seconds.
        if restoredHash == nil, hasSameAudio { entry.keepPlaceAsText() }
    }

    /// Reads and checks the manifest: the versions first, before anything else in it is read.
    private nonisolated static func manifest(from data: Data) throws -> BackupManifest {
        func invalid() -> NSError {
            NSError(domain: "Backup", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid manifest format"])
        }
        guard let header = try? BackupManifest.header(of: data) else { throw invalid() }
        if let mismatch = header.versionMismatch {
            throw NSError(
                domain: "Backup", code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "This backup cannot be restored. \(mismatch.localizedDescription) Nothing was changed."
                ])
        }
        guard let manifest = try? JSONDecoder().decode(BackupManifest.self, from: data) else { throw invalid() }
        guard manifest.hasPlausibleVersions else { throw refusal("a record in it has an impossible version.") }
        guard manifest.hasUniqueIDs else { throw refusal("it names a record twice.") }
        return manifest
    }

    @concurrent
    private nonisolated static func removeItems(_ urls: [URL]) async {
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Unzipping, reading and copying run off the main actor, for the entries the backup will update; the
    /// merge into SwiftData runs on it without suspending, on objects fetched after the last suspension.
    /// Pending changes are saved before the merge, so one that fails is rolled back whole and nothing else is.
    func restoreBackup(
        from archiveURL: URL, modelContext: ModelContext, books: BookStorage = BookStorage(),
        save: (ModelContext) throws -> Void = { try $0.save() }
    ) async throws {
        let scoped = archiveURL.startAccessingSecurityScopedResource()
        defer { if scoped { archiveURL.stopAccessingSecurityScopedResource() } }

        let backup = try await Self.unpack(archiveURL)
        var unusedAudio: [URL] = []
        var loadedAssets: [UUID: LoadedAssets] = [:]
        defer {
            // Audio still in `loadedAssets` was copied for an entry the backup did not apply to after all
            // (a sync made it newer meanwhile), or the restore failed before using it.
            let leftovers = unusedAudio + loadedAssets.values.compactMap(\.audio?.url) + [backup.tempDir]
            Task { await Self.removeItems(leftovers) }
        }
        let contentDir = backup.contentDir

        let manifest = try Self.manifest(from: backup.manifest)
        let fm = FileManager.default

        // A crafted archive is rejected whole, before anything is read from it or changed.
        for file in manifest.files { _ = try ImportArchive.file(file.name, in: contentDir, folder: file.directory) }

        // Every document and resource is checked against its hash before anything changes.
        let bookChecks = manifest.folders.compactMap { item in
            item.bookDataHash.map { BookCheck(folderID: item.id, dataHash: $0) }
        }
        let chapterChecks = manifest.entries.filter { $0.contentKind == .document }.map {
            ChapterCheck(id: $0.id, folderID: $0.folderId, file: $0.documentFile, hash: $0.documentHash)
        }
        let verifiedBooks = try await Self.verifyBooks(bookChecks, chapters: chapterChecks, in: contentDir)

        // The files of the books this device lacks go to staging, outside the library, before the merge. What the
        // device has is never replaced: its source file stays whatever the backup holds.
        var plan: [UUID: [String: URL]] = [:]
        var restoredSources: Set<UUID> = []
        let localManifests = Dictionary(
            uniqueKeysWithValues: try modelContext.fetch(FetchDescriptor<Folder>()).map {
                ($0.id, $0.bookManifest?.sourceFileName)
            })
        for item in manifest.folders {
            let id = item.id
            guard let payload = verifiedBooks[id] else { continue }
            let directory = contentDir.appendingPathComponent("books/\(id.uuidString)")
            var files: [String: URL] = [:]
            for hash in Set(payload.resources.map(\.hash)) {
                files[hash] = directory.appendingPathComponent("resources/\(hash)")
            }
            let source = directory.appendingPathComponent("source")
            let localSource = localManifests[id].flatMap { $0 }
            if item.hasBookSource, fm.fileExists(atPath: source.path),
                localSource.flatMap({ books.file(named: $0, of: id) }) == nil
            {
                files[BookImportService.sourceFileName] = source
                restoredSources.insert(id)
            }
            plan[id] = files
        }
        let staged = try await Self.stageBookFiles(plan, in: books)
        var committed = false
        defer {
            if !committed { for (id, made) in staged { books.unstage(made, of: id) } }
        }

        // Load only what the backup will update: entries missing here, or older here than in the backup.
        var archived: [UUID: ArchivedAssets] = [:]
        let localUpdatedAt = Dictionary(
            uniqueKeysWithValues: try modelContext.fetch(FetchDescriptor<Entry>()).map { ($0.id, $0.updatedAt) })
        for item in manifest.entries {
            if let local = localUpdatedAt[item.id], item.updatedAt <= local { continue }
            func file(_ name: String?, in directory: String) -> URL? {
                name.map { contentDir.appendingPathComponent(directory).appendingPathComponent($0) }
            }
            archived[item.id] = ArchivedAssets(
                text: file(item.textFile, in: "texts"), document: file(item.documentFile, in: "documents"),
                tokens: file(item.tokensFile, in: "tokens"),
                audio: file(item.audioFile, in: "audio").flatMap { fm.fileExists(atPath: $0.path) ? $0 : nil })
        }
        loadedAssets = try await Self.loadAssets(archived)
        let timingsChecks = manifest.entries.compactMap { item -> TimingsCheck? in
            guard let assets = loadedAssets[item.id], let hash = assets.audio?.hash ?? item.audioHash else {
                return nil
            }
            return TimingsCheck(
                title: item.title, body: assets.body, document: assets.document, tokens: assets.tokens, audioHash: hash,
                tokensAudioHash: item.tokensAudioHash,
                identity: TextIdentity(version: item.tokensProjectionVersion, hash: item.tokensTextHash))
        }
        try await Self.verifyTimings(timingsChecks)

        // Nothing is changed yet, and from here on the merge does not suspend. Erasing the library cancels a restore.
        try Task.checkCancellation()
        try LibraryTransaction.run(in: modelContext, changingAudioOf: Array(loadedAssets.keys), save: save) {
            try merge(
                manifest, from: contentDir, books: verifiedBooks, restoredSources: restoredSources,
                assets: &loadedAssets, unusedAudio: &unusedAudio,
                into: modelContext, $0)
        }
        committed = true
        for id in staged.keys { books.finish(id) }
    }

    /// Merges the backup's records into the library, as a part of `transaction`.
    /// - Parameters:
    ///   - loadedAssets: the texts and audio of the entries to update; what is left was not needed.
    ///   - unusedAudio: gets the audio that was loaded and not taken.
    private func merge(
        _ manifest: BackupManifest, from contentDir: URL,
        books verifiedBooks: [UUID: BookDataPayload], restoredSources: Set<UUID>,
        assets loadedAssets: inout [UUID: LoadedAssets], unusedAudio: inout [URL], into modelContext: ModelContext,
        _ transaction: LibraryTransaction
    ) throws {
        let fm = FileManager.default

        let folderDescriptor = FetchDescriptor<Folder>()
        let existingFolders = try modelContext.fetch(folderDescriptor)
        var folderMap = Dictionary(uniqueKeysWithValues: existingFolders.map { ($0.id, $0) })

        let entryDescriptor = FetchDescriptor<Entry>()
        let existingEntries = try modelContext.fetch(entryDescriptor)
        var entryMap = Dictionary(uniqueKeysWithValues: existingEntries.map { ($0.id, $0) })
        let tombstones = Dictionary(
            uniqueKeysWithValues: try modelContext.fetch(FetchDescriptor<Tombstone>()).map { ($0.id, $0) })
        /// A record that was not here keeps the backup's version, so that sync compares it with what was published
        /// before. Restoring what was deleted here is deliberate: its tombstone goes, and the version outranks it, so
        /// that it comes back on the other devices too.
        func takeVersion(of saved: some LibraryRecord, as new: some Versionable) {
            new.version = saved.version
            new.observedVersion = saved.observedVersion
            guard let tombstone = tombstones[saved.id] else { return }
            modelContext.delete(tombstone)
            new.version = max(saved.version, tombstone.version) + 1
        }
        /// A record here that took the backup's contents: a local change, which outranks both copies.
        func outrank(_ saved: some LibraryRecord, in existing: some Versionable) {
            // Also a deletion made elsewhere that waits here, which `observedVersion` holds (`SyncEngine`).
            existing.version = max(existing.version, existing.observedVersion, saved.version, saved.observedVersion) + 1
            existing.observedVersion = existing.version
        }
        /// Entries whose notes may not match their body (body replaced, or notes imported) — re-anchored at the end.
        var entriesToReanchor: Set<UUID> = []

        // 1. Process Folders
        for item in manifest.folders {
            let id = item.id
            let applyCover: (Folder, String?) throws -> Void = { folder, cName in
                // The backup was made before the cover came: a sync brings it, unless it is here.
                let awaited = item.awaitsCover ? item.coverHash : nil
                if let awaited, folder.coverHash == awaited {
                    folder.awaitedCoverHash = nil
                    return
                }
                folder.awaitedCoverHash = awaited
                if let oldName = folder.coverImageName, oldName != cName,
                    let old = CoverImageManager.shared.getURL(for: oldName)
                {
                    transaction.discards(old)
                }
                if let cName {
                    let coverURL = contentDir.appendingPathComponent("covers").appendingPathComponent(cName)
                    if fm.fileExists(atPath: coverURL.path), let uiImage = PlatformImage(contentsOfFile: coverURL.path)
                    {
                        folder.coverImageName = CoverImageManager.shared.saveImage(uiImage)
                        if let newName = folder.coverImageName,
                            let savedURL = CoverImageManager.shared.getURL(for: newName)
                        {
                            transaction.adds(savedURL)
                            folder.coverHash = try FileHashing.sha256(url: savedURL)
                        } else {
                            folder.coverHash = nil
                        }
                    } else {
                        folder.coverImageName = nil
                        folder.coverHash = nil
                    }
                } else {
                    folder.coverImageName = nil
                    folder.coverHash = nil
                }
            }

            if let existing = folderMap[id] {
                if item.updatedAt > existing.updatedAt {
                    existing.name = item.name
                    existing.updatedAt = item.updatedAt
                    existing.sortOrder = item.sortOrder
                    existing.iconName = item.iconName
                    outrank(item, in: existing)
                    existing.takeBookMetadata(of: item.record)
                    try applyCover(existing, item.coverFile)
                }
            } else {
                let newFolder = Folder(
                    id: id, name: item.name, createdAt: item.createdAt, updatedAt: item.updatedAt,
                    sortOrder: item.sortOrder, iconName: item.iconName)
                newFolder.takeBookMetadata(of: item.record)
                try applyCover(newFolder, item.coverFile)
                takeVersion(of: item, as: newFolder)
                modelContext.insert(newFolder)
                folderMap[id] = newFolder
            }
            if let folder = folderMap[id], let payload = verifiedBooks[id] {
                if folder.bookManifest == nil {
                    let manifest = try Folder.manifest(of: payload)
                    manifest.sourceFileName = restoredSources.contains(id) ? BookImportService.sourceFileName : nil
                    modelContext.insert(manifest)
                    folder.bookManifest = manifest
                    folder.bookDataHash = item.bookDataHash
                } else if restoredSources.contains(id), let manifest = folder.bookManifest {
                    // The device had no source file: the backup's is the one it keeps now.
                    manifest.sourceFileName = BookImportService.sourceFileName
                }
            }
            folderMap[id]?.mergeContinuousPlayback(
                item.continuousPlayback, updatedAt: item.continuousPlaybackUpdatedAt)
            folderMap[id]?.mergeLastEntry(item.lastEntryID, updatedAt: item.lastEntryUpdatedAt)
            folderMap[id]?.mergeSpeechSettings(item.speechSettings)
        }

        // 2. Process Entries
        for item in manifest.entries {
            let id = item.id
            // Loaded only for entries the backup updates. One that was newer here when they were loaded
            // stays as it is, even if a sync deleted it meanwhile; its text was not read. Its position
            // still merges, because positions have their own date.
            guard let assets = loadedAssets.removeValue(forKey: id) else {
                if let existing = entryMap[id] {
                    Self.mergeRestoredPosition(
                        from: item.record, recordIsNewer: false, restoredHash: nil,
                        into: existing)
                }
                continue
            }
            let body = assets.body

            let targetFolder = item.folderId.flatMap { folderMap[$0] }
            var keepsRecording = false

            /// Runs `update` and gives the entry the backup's tokens and audio.
            /// - Parameter audio: the backup's audio, nil when it has none or a recording here stays.
            func applyAssets(to entry: Entry, audio: ImportedAudio?, update: (Entry) -> Void) throws {
                let hasTimings = item.tokensFile != nil
                let tokens = hasTimings ? assets.tokens : entry.tokens
                let timingsIdentity = TextIdentity(
                    version: item.tokensProjectionVersion, hash: item.tokensTextHash)
                // The timings' identity comes only with the timings; kept timings keep their own.
                func takeTimings(_ entry: Entry) {
                    guard hasTimings else { return }
                    entry.setTimings(
                        tokens, projectionVersion: item.tokensProjectionVersion,
                        textHash: item.tokensTextHash, audioHash: item.tokensAudioHash)
                }
                // Installed even when the stored hashes match: they don't prove what the local file holds.
                guard let audio, let tokens, let identity = timingsIdentity else {
                    let previousTokens = entry.tokens
                    let backupHash = item.audioHash
                    // Audio the backup does not have here follows the backup's text as it follows an edit.
                    if entry.audioHash != nil, entry.audioHash != backupHash {
                        if entry.hasRecording, !keepsRecording {
                            AudioLibrary.removeAudio(from: entry, within: transaction)
                        } else if entry.contentKind == .markdown {
                            try AudioLibrary.changeText(of: entry, to: body, within: transaction)
                        }
                    }
                    let keepsAudio = entry.audioHash != nil && entry.audioHash != backupHash
                    if !keepsAudio { takeTimings(entry) }
                    update(entry)
                    // The backup has no file for a chapter that had audio: its text and place stay, and the audio
                    // is missing here.
                    if entry.audioHash == nil, let backupHash {
                        entry.audioHash = backupHash
                        entry.fileSize = item.fileSize
                        entry.audioOrigin = item.audioOrigin
                        entry.localAudioState = .missing
                    }
                    if item.audioHash == entry.audioHash { entry.keepPlaceAsText(previousTimings: previousTokens) }
                    return
                }
                try AudioLibrary.install(
                    audio.url, as: audio.url, in: entry, tokens: tokens, timingsIdentity: identity,
                    text: AudioLibrary.TimedText(identity: identity, length: .max), hash: audio.hash,
                    within: transaction
                ) { entry in
                    entry.audioOrigin = item.audioOrigin
                    update(entry)
                }
            }

            if let existing = entryMap[id] {
                // Imported content is immutable: a chapter with another document keeps its own, and its audio.
                let hasOtherDocument =
                    assets.document != nil && existing.documentHash != nil
                    && existing.documentHash != item.documentHash
                let isNewer = item.updatedAt > existing.updatedAt
                var blocked = false
                switch AudioLibrary.fateOfRecording(
                    of: existing,
                    text: assets.document == nil ? MarkdownProjection.make(body: body) : existing.projection,
                    audioHash: assets.audio?.hash ?? item.audioHash,
                    audioIsRecording: assets.audio != nil
                        && item.audioOrigin?.generated == nil,
                    deleted: item.deletedRecordings)
                {
                case .givesWay: break
                case .stays: keepsRecording = true
                case .blocks: blocked = true
                }
                let audio = keepsRecording ? nil : assets.audio
                if isNewer, !hasOtherDocument, !blocked {
                    if keepsRecording, let unused = assets.audio { unusedAudio.append(unused.url) }
                    if existing.body != body { entriesToReanchor.insert(existing.id) }
                    let documentChanges = assets.document != nil && existing.documentHash == nil
                    if documentChanges { entriesToReanchor.insert(existing.id) }
                    try applyAssets(to: existing, audio: audio) { existing in
                        existing.title = item.title
                        existing.mergeDeletedRecordings(item.deletedRecordings)
                        if let document = assets.document {
                            if documentChanges { existing.setDocument(document) }
                        } else {
                            existing.replaceBody(body)
                        }
                        existing.takeContentFields(of: item.record)
                        existing.updatedAt = item.updatedAt
                        outrank(item, in: existing)
                        existing.folder = targetFolder
                        existing.sortOrder = item.sortOrder
                        if let hash = audio?.hash {
                            existing.position.dropSecondsThatCannotFollow(to: hash)
                        }
                        Self.mergeRestoredPosition(
                            from: item.record, recordIsNewer: true,
                            restoredHash: audio?.hash, into: existing)
                    }
                } else {
                    // A sync made it newer while the files were loading, it holds another document, or the backup's
                    // copy would cost a recording that may be the only one.
                    if let audio = assets.audio { unusedAudio.append(audio.url) }
                    Self.mergeRestoredPosition(
                        from: item.record, recordIsNewer: false, restoredHash: nil,
                        into: existing)
                }
            } else {
                let newEntry = Entry(
                    id: id, title: item.title, body: body, createdAt: item.createdAt, updatedAt: item.updatedAt,
                    sortOrder: item.sortOrder)
                try applyAssets(to: newEntry, audio: assets.audio) { newEntry in
                    takeVersion(of: item, as: newEntry)
                    newEntry.deletedRecordings = item.deletedRecordings
                    newEntry.folder = targetFolder
                    if let document = assets.document {
                        newEntry.setDocument(document)
                        newEntry.sourceRefs = item.folderId.flatMap {
                            verifiedBooks[$0]?.sourceRefs[id.uuidString]
                        }
                    }
                    newEntry.takeContentFields(of: item.record)
                    if newEntry.contentKind == .markdown { newEntry.recordBodyIdentity() }
                    Self.mergeRestoredPosition(
                        from: item.record, recordIsNewer: true,
                        restoredHash: assets.audio?.hash, into: newEntry)
                    modelContext.insert(newEntry)
                }
                entryMap[id] = newEntry
            }
        }

        // Dated fields merge by their own date, whether or not the entry itself was restored.
        for item in manifest.entries {
            entryMap[item.id]?.mergeFinished(at: item.finishedAt, updatedAt: item.finishedUpdatedAt)
            entryMap[item.id]?.mergeAudioSource(item.audioSource, updatedAt: item.audioSourceUpdatedAt)
        }

        // The reading place of a book needs its chapter and the chapter's text, so it merges once the entries are in.
        for item in manifest.folders { folderMap[item.id]?.mergeReadingPlace(item.readingPlace) }

        // 3. Process Notes
        let existingNotes = try modelContext.fetch(FetchDescriptor<Note>())
        let noteMap = Dictionary(uniqueKeysWithValues: existingNotes.map { ($0.id, $0) })
        for record in manifest.notes {
            // Skip notes whose entry wasn't restored and isn't local (e.g. its text file is missing).
            guard entryMap[record.entryId] != nil else { continue }
            if let existing = noteMap[record.id] {
                guard record.updatedAt > existing.updatedAt else { continue }
                existing.takeContents(of: record)
                existing.updatedAt = record.updatedAt
                outrank(record, in: existing)
            } else {
                let note = Note(record)
                // Restoring what was deleted here is deliberate: see `takeVersion`.
                takeVersion(of: record, as: note)
                modelContext.insert(note)
            }
            entriesToReanchor.insert(record.entryId)
        }

        // Imported notes carry ranges from the backed-up body, which may differ from the local one
        // (local body newer); local notes may point into a body the backup just replaced.
        NoteAnchoring.reanchorNotes(ofEntries: entriesToReanchor, in: modelContext)
    }
}
