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
        fileprivate let manifest: Data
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

        var manifestItems: [[String: Any]] = []

        let documentsURL = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]

        for folder in folders {
            var item: [String: Any] = [
                "type": "folder",
                "id": folder.id.uuidString,
                "name": folder.name,
                "createdAt": folder.createdAt.timeIntervalSince1970,
                "updatedAt": folder.updatedAt.timeIntervalSince1970,
                "sortOrder": folder.sortOrder,
                "iconName": folder.iconName,
                "version": folder.version,
                "observedVersion": folder.observedVersion,
            ]
            item["continuousPlayback"] = folder.continuousPlayback
            if let continuousAt = folder.continuousPlaybackUpdatedAt {
                item["continuousPlaybackUpdatedAt"] = continuousAt.timeIntervalSince1970
            }
            item["kind"] = folder.kind.rawValue
            if let speech = folder.speechSettings {
                item["speech"] = [
                    "voice": speech.voice, "speed": speech.speed, "updatedAt": speech.updatedAt.timeIntervalSince1970,
                ]
            }
            item["credits"] = folder.credits.map { ["name": $0.name, "role": $0.role] }
            if let language = folder.language { item["language"] = language }
            if let description = folder.folderDescription { item["folderDescription"] = description }
            if let lastEntryID = folder.lastEntryID { item["lastEntryID"] = lastEntryID.uuidString }
            if let lastEntryAt = folder.lastEntryUpdatedAt {
                item["lastEntryUpdatedAt"] = lastEntryAt.timeIntervalSince1970
            }
            if let place = folder.readingPlace {
                item["readingPlace"] = [
                    "entryID": place.entryID.uuidString, "offset": place.offset,
                    "projectionVersion": place.projectionVersion, "textHash": place.textHash,
                    "updatedAt": place.updatedAt.timeIntervalSince1970,
                ]
            }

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
                item["bookDataHash"] = hash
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
                    item["bookSourceSaved"] = true
                }
            }

            if let coverName = folder.coverImageName {
                if let coverURL = CoverImageManager.shared.getURL(for: coverName), fm.fileExists(atPath: coverURL.path)
                {
                    let ext = coverURL.pathExtension
                    let newName = "\(folder.id.uuidString).\(ext)"
                    if addSnapshot(of: coverURL, at: "covers/\(newName)") {
                        item["coverImageName"] = newName
                    }
                }
            }

            // The cover its record names, still on its way from another device.
            if let hash = folder.awaitedCoverHash { item["awaitedCoverHash"] = hash }

            manifestItems.append(item)
        }

        for entry in entries {
            var item: [String: Any] = [
                "type": "entry",
                "id": entry.id.uuidString,
                "title": entry.title,
                "createdAt": entry.createdAt.timeIntervalSince1970,
                "updatedAt": entry.updatedAt.timeIntervalSince1970,
                "sortOrder": entry.sortOrder,
                "folderId": entry.folder?.id.uuidString ?? "",
                "version": entry.version,
                "observedVersion": entry.observedVersion,
            ]
            // Seconds of other audio than the entry's would be read as its own.
            if entry.lastPosition == nil || entry.position.secondsBelong(to: entry.audioHash) {
                if let lastPos = entry.lastPosition {
                    item["lastPosition"] = lastPos
                }
                if let lastPosAt = entry.lastPositionUpdatedAt {
                    item["lastPositionUpdatedAt"] = lastPosAt.timeIntervalSince1970
                }
            }
            if let textOffset = entry.textOffset, let textOffsetAt = entry.textOffsetUpdatedAt {
                item["textOffset"] = textOffset
                item["textOffsetUpdatedAt"] = textOffsetAt.timeIntervalSince1970
                if let value = entry.textOffsetProjectionVersion { item["textOffsetProjectionVersion"] = value }
                if let value = entry.textOffsetTextHash { item["textOffsetTextHash"] = value }
                // The text the offset is in.
                item["bodyHash"] = FileHashing.sha256(string: entry.body)
            }
            if let finishedAt = entry.finishedAt {
                item["finishedAt"] = finishedAt.timeIntervalSince1970
            }
            if let finishedUpdatedAt = entry.finishedUpdatedAt {
                item["finishedUpdatedAt"] = finishedUpdatedAt.timeIntervalSince1970
            }
            // The audio the position belongs to.
            item["audioHash"] = Self.audioIdentity(of: entry) ?? Self.unknownAudio
            Self.writeContentFields(of: entry, to: &item)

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
                item["doc_filename"] = documentName
            } else {
                let textName = "\(entry.id.uuidString).txt"
                files.append(ArchiveFile(data: Data(entry.body.utf8), path: "texts/\(textName)"))
                item["text_filename"] = textName
            }

            if !entry.deletedRecordings.isEmpty { item["deletedRecordings"] = entry.deletedRecordings }
            item["audioSource"] = entry.audioSource.rawValue
            if let sourceAt = entry.audioSourceUpdatedAt {
                item["audioSourceUpdatedAt"] = sourceAt.timeIntervalSince1970
            }

            if let tokens = entry.tokens {
                let tokenName = "\(entry.id.uuidString)_tokens.json"
                files.append(ArchiveFile(data: tokens, path: "tokens/\(tokenName)"))
                item["tokens_filename"] = tokenName
                if let value = entry.tokensProjectionVersion { item["tokensProjectionVersion"] = value }
                if let value = entry.tokensTextHash { item["tokensTextHash"] = value }
                if let value = entry.tokensAudioHash { item["tokensAudioHash"] = value }
            }

            // The identity of the audio goes with the chapter even when its file does not (freed, or not here), so a
            // restore can tell a chapter that had audio from one that never did.
            if let hash = entry.audioHash {
                // `audioHash` above names the audio the position's seconds belong to; this is the entry's own.
                item["entryAudioHash"] = hash
                if let size = entry.fileSize { item["fileSize"] = size }
                if let origin = entry.audioOrigin?.jsonObject { item["audio_origin"] = origin }
            }
            if let audioURL = entry.audioFileURL {
                let currentAudioURL = documentsURL.appendingPathComponent(audioURL.lastPathComponent)
                if fm.fileExists(atPath: currentAudioURL.path) {
                    let ext = currentAudioURL.pathExtension
                    let newName = "\(entry.id.uuidString).\(ext)"
                    if addSnapshot(of: currentAudioURL, at: "audio/\(newName)") {
                        item["audio_filename"] = newName
                        if let hash = entry.audioHash {
                            audio.append(
                                ArchivedAudio(
                                    entryID: entry.id, title: entry.title, path: "audio/\(newName)", hash: hash))
                        }
                        if let origin = entry.audioOrigin?.jsonObject { item["audio_origin"] = origin }
                    }
                }
            }

            manifestItems.append(item)
        }

        let notes = try modelContext.fetch(FetchDescriptor<Note>())
        for note in notes {
            var item: [String: Any] = [
                "type": "note",
                "id": note.id.uuidString,
                "entryId": note.entryId.uuidString,
                "quote": note.quote,
                "comment": note.comment,
                "rangeLocation": note.rangeLocation,
                "rangeLength": note.rangeLength,
                "createdAt": note.createdAt.timeIntervalSince1970,
                "updatedAt": note.updatedAt.timeIntervalSince1970,
                "version": note.version,
                "observedVersion": note.observedVersion,
            ]
            // The text identity the range was made in.
            if let projectionVersion = note.projectionVersion { item["projectionVersion"] = projectionVersion }
            if let renderedTextHash = note.renderedTextHash { item["renderedTextHash"] = renderedTextHash }
            manifestItems.append(item)
        }

        // The header declares every format the archive depends on; restore checks all of them before it changes
        // anything.
        var manifest = Self.header
        manifest["items"] = manifestItems

        let manifestData = try JSONSerialization.data(withJSONObject: manifest, options: .prettyPrinted)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm"
        let dateString = formatter.string(from: Date())
        return PreparedBackup(
            stagingDir: tempDir, manifest: manifestData, files: files, audio: audio,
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
        try manifest(backup.manifest, without: Set(damaged.map(\.entryID.uuidString)))
            .write(to: tempDir.appendingPathComponent("manifest.json"))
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

    /// The manifest with the audio files of these entries left out; their hashes stay.
    private nonisolated static func manifest(_ data: Data, without entries: Set<String>) throws -> Data {
        guard !entries.isEmpty, var manifest = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let items = manifest["items"] as? [[String: Any]]
        else { return data }
        manifest["items"] = items.map { item in
            guard item["type"] as? String == "entry", entries.contains(item["id"] as? String ?? "") else { return item }
            var item = item
            item["audio_filename"] = nil
            return item
        }
        return try JSONSerialization.data(withJSONObject: manifest, options: .prettyPrinted)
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
    /// backup; otherwise the backup's audio hash must match the local one. A position cleared by an earlier
    /// version of the app (a date without seconds) carries its date to an entry without a position.
    /// Backups made before positions carried a date count theirs as of the entry's date, and only when the
    /// entry itself is newer than the local one, as restores did before; they carry no audio hash either.
    private static func mergeRestoredPosition(
        from item: [String: Any], recordUpdatedAt: Date, recordIsNewer: Bool, restoredHash: String?,
        into entry: Entry
    ) {
        var saved = ReadingPosition(
            textOffset: item["textOffset"] as? Int, textOffsetUpdatedAt: date(item["textOffsetUpdatedAt"]),
            textProjectionVersion: item["textOffsetProjectionVersion"] as? Int,
            textHash: item["textOffsetTextHash"] as? String)
        // The offset applies to the text identity it was made in.
        let takesText = saved.fits(entry.textIdentity)

        if restoredHash != nil || sameAudio(item, entry) {
            let savedDate = date(item["lastPositionUpdatedAt"])
            if let seconds = item["lastPosition"] as? TimeInterval {
                saved.seconds = seconds
                saved.secondsUpdatedAt = savedDate ?? (recordIsNewer ? recordUpdatedAt : nil)
                saved.audioHash = restoredHash ?? entry.audioHash
            } else if let savedDate, entry.lastPosition == nil,
                savedDate > (entry.lastPositionUpdatedAt ?? .distantPast)
            {
                entry.lastPositionUpdatedAt = savedDate
            }
        }
        // The hash of the audio about to be installed, when the backup brings it.
        entry.position.merge(saved, takesText: takesText, audioHash: restoredHash ?? entry.audioHash)
        // Without audio from the backup, the entry's own audio and timings are in place to read the seconds.
        if restoredHash == nil, sameAudio(item, entry) { entry.keepPlaceAsText() }
    }

    /// The entry's content kind, progress length and text identity fields.
    private static func writeContentFields(of entry: Entry, to item: inout [String: Any]) {
        item["contentKind"] = entry.contentKind.rawValue
        item["isPrimary"] = entry.isPrimary
        if let documentHash = entry.documentHash { item["documentHash"] = documentHash }
        if let length = entry.renderedTextLength { item["renderedTextLength"] = length }
        if let value = entry.projectionVersion { item["projectionVersion"] = value }
        if let value = entry.renderedTextHash { item["renderedTextHash"] = value }
        // The identities of the position and of the timings are written next to what they describe.
    }

    private static func readContentFields(from item: [String: Any], into entry: Entry) {
        entry.contentKind = (item["contentKind"] as? String).flatMap(EntryContentKind.init) ?? .markdown
        entry.isPrimary = item["isPrimary"] as? Bool ?? true
        entry.documentHash = item["documentHash"] as? String
        entry.renderedTextLength = item["renderedTextLength"] as? Int
        // A Markdown entry's identity is that of its text, set where the body is set; a document takes the
        // backup's.
        if entry.contentKind != .markdown {
            entry.projectionVersion = item["projectionVersion"] as? Int
            entry.renderedTextHash = item["renderedTextHash"] as? String
        }
    }

    private static func readBookMetadata(from item: [String: Any], into folder: Folder) {
        folder.kind = (item["kind"] as? String).flatMap(FolderKind.init) ?? .collection
        folder.credits = (item["credits"] as? [[String: String]] ?? []).compactMap { credit in
            guard let name = credit["name"], let role = credit["role"] else { return nil }
            return Credit(name: name, role: role)
        }
        folder.language = item["language"] as? String
        folder.folderDescription = item["folderDescription"] as? String
    }

    /// The formats a backup made by this build declares.
    nonisolated static var header: [String: Any] {
        [
            "version": FormatVersions.backupFormat,
            "documentSchemaVersion": FormatVersions.documentSchema,
            "projectionVersion": FormatVersions.projection,
        ]
    }

    /// Refuses a backup whose header names a format of another version, before anything is read from it.
    nonisolated static func checkHeader(_ manifest: [String: Any]) throws {
        if let mismatch = FormatVersions.backupMismatch(
            format: manifest["version"] as? Int, documentSchema: manifest["documentSchemaVersion"] as? Int,
            projection: manifest["projectionVersion"] as? Int)
        {
            throw NSError(
                domain: "Backup", code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "This backup cannot be restored. \(mismatch.localizedDescription) Nothing was changed."
                ])
        }
    }

    private static func speechSettings(from data: [String: Any]?) -> BookSpeechSettings? {
        guard let data, let voice = data["voice"] as? String, let speed = data["speed"] as? Double,
            let updatedAt = date(data["updatedAt"])
        else { return nil }
        return BookSpeechSettings(voice: voice, speed: speed, updatedAt: updatedAt)
    }

    private static func readingPlace(from data: [String: Any]) -> BookReadingPlace? {
        guard let entryID = (data["entryID"] as? String).flatMap(UUID.init(uuidString:)),
            let offset = data["offset"] as? Int, let version = data["projectionVersion"] as? Int,
            let hash = data["textHash"] as? String, let date = date(data["updatedAt"])
        else { return nil }
        return BookReadingPlace(
            entryID: entryID, offset: offset, projectionVersion: version, textHash: hash, updatedAt: date)
    }

    /// Whether a record saved with this date is newer than the one here. Compared as it is saved: that rounds a date, so
    /// one made from it again can be later than the date it was saved from.
    private static func isLater(_ saved: TimeInterval, than date: Date) -> Bool { saved > date.timeIntervalSince1970 }

    private static func date(_ value: Any?) -> Date? {
        (value as? TimeInterval).map { Date(timeIntervalSince1970: $0) }
    }

    /// Saved in a backup for an entry whose audio file has no hash yet.
    private static let unknownAudio = "unknown"

    /// The audio an entry's position belongs to: its hash, an empty string without audio, or nil when the
    /// entry has an audio file whose hash is not known yet.
    private static func audioIdentity(of entry: Entry) -> String? {
        if let hash = entry.audioHash { return hash }
        return entry.audioFileURL == nil ? "" : nil
    }

    /// Whether the backup's position was measured in the entry's audio. Backups made before audio identity was
    /// saved count as the same audio, as restores did before; an unknown identity on either side does not.
    private static func sameAudio(_ item: [String: Any], _ entry: Entry) -> Bool {
        guard let saved = item["audioHash"] as? String else { return true }
        guard saved != unknownAudio, let local = audioIdentity(of: entry) else { return false }
        return saved == local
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

        let manifest = try JSONSerialization.jsonObject(with: backup.manifest) as? [String: Any]
        try Self.checkHeader(manifest ?? [:])
        guard let listedItems = manifest?["items"] as? [[String: Any]] else {
            throw NSError(domain: "Backup", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid manifest format"])
        }
        let manifestItems = listedItems
        let fm = FileManager.default

        // An edit goes on from a record's version, and the other devices refuse one too great for that.
        for item in manifestItems {
            for case let version as NSNumber in [item["version"], item["observedVersion"]]
            where !SyncManifest.plausibleVersions.contains(version.doubleValue) {
                throw Self.refusal("a record in it has an impossible version.")
            }
        }

        // A crafted archive is rejected whole, before anything is read from it or changed.
        let namedFiles = [
            ("text_filename", "texts"), ("doc_filename", "documents"), ("tokens_filename", "tokens"),
            ("audio_filename", "audio"), ("coverImageName", "covers"),
        ]
        for item in manifestItems {
            for (key, folder) in namedFiles {
                guard let name = item[key] as? String else { continue }
                _ = try ImportArchive.file(name, in: contentDir, folder: folder)
            }
        }

        // Every document and resource is checked against its hash before anything changes.
        var bookChecks: [BookCheck] = []
        var chapterChecks: [ChapterCheck] = []
        for item in manifestItems {
            let id = (item["id"] as? String).flatMap(UUID.init(uuidString:))
            if item["type"] as? String == "folder", let id, let hash = item["bookDataHash"] as? String {
                bookChecks.append(BookCheck(folderID: id, dataHash: hash))
            } else if item["type"] as? String == "entry", item["contentKind"] as? String == "document" {
                guard let id else { throw Self.refusal("a chapter has no valid ID.") }
                chapterChecks.append(
                    ChapterCheck(
                        id: id, folderID: (item["folderId"] as? String).flatMap(UUID.init(uuidString:)),
                        file: item["doc_filename"] as? String, hash: item["documentHash"] as? String))
            }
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
        for item in manifestItems where item["type"] as? String == "folder" {
            guard let id = (item["id"] as? String).flatMap(UUID.init(uuidString:)), let payload = verifiedBooks[id]
            else { continue }
            let directory = contentDir.appendingPathComponent("books/\(id.uuidString)")
            var files: [String: URL] = [:]
            for hash in Set(payload.resources.map(\.hash)) {
                files[hash] = directory.appendingPathComponent("resources/\(hash)")
            }
            let source = directory.appendingPathComponent("source")
            let localSource = localManifests[id].flatMap { $0 }
            if item["bookSourceSaved"] as? Bool == true, fm.fileExists(atPath: source.path),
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
        // A hand-edited archive may list an entry twice: only its newest record is restored, with its own files.
        var newestRecord: [UUID: (index: Int, updatedAt: TimeInterval)] = [:]
        for (index, item) in manifestItems.enumerated() where item["type"] as? String == "entry" {
            guard let idString = item["id"] as? String, let id = UUID(uuidString: idString),
                item["title"] is String, item["text_filename"] is String || item["doc_filename"] is String,
                let updatedAtTime = item["updatedAt"] as? TimeInterval
            else { continue }
            if let newest = newestRecord[id], newest.updatedAt >= updatedAtTime { continue }
            newestRecord[id] = (index, updatedAtTime)
        }
        func isNewestRecord(_ index: Int, of id: UUID) -> Bool { newestRecord[id]?.index == index }

        var archived: [UUID: ArchivedAssets] = [:]
        let localUpdatedAt = Dictionary(
            uniqueKeysWithValues: try modelContext.fetch(FetchDescriptor<Entry>()).map { ($0.id, $0.updatedAt) })
        for (index, item) in manifestItems.enumerated() where item["type"] as? String == "entry" {
            guard let idString = item["id"] as? String, let id = UUID(uuidString: idString),
                isNewestRecord(index, of: id),
                let updatedAtTime = item["updatedAt"] as? TimeInterval,
                item["text_filename"] is String || item["doc_filename"] is String
            else { continue }
            if let local = localUpdatedAt[id], !Self.isLater(updatedAtTime, than: local) { continue }
            let audio = (item["audio_filename"] as? String).map {
                contentDir.appendingPathComponent("audio").appendingPathComponent($0)
            }
            archived[id] = ArchivedAssets(
                text: (item["text_filename"] as? String).map {
                    contentDir.appendingPathComponent("texts").appendingPathComponent($0)
                },
                document: (item["doc_filename"] as? String).map {
                    contentDir.appendingPathComponent("documents").appendingPathComponent($0)
                },
                tokens: (item["tokens_filename"] as? String).map {
                    contentDir.appendingPathComponent("tokens").appendingPathComponent($0)
                },
                audio: audio.flatMap { fm.fileExists(atPath: $0.path) ? $0 : nil })
        }
        loadedAssets = try await Self.loadAssets(archived)
        var timingsChecks: [TimingsCheck] = []
        for (index, item) in manifestItems.enumerated() where item["type"] as? String == "entry" {
            guard let id = (item["id"] as? String).flatMap(UUID.init(uuidString:)), isNewestRecord(index, of: id),
                let assets = loadedAssets[id], let hash = assets.audio?.hash ?? item["entryAudioHash"] as? String
            else { continue }
            timingsChecks.append(
                TimingsCheck(
                    title: item["title"] as? String ?? "", body: assets.body, document: assets.document,
                    tokens: assets.tokens, audioHash: hash, tokensAudioHash: item["tokensAudioHash"] as? String,
                    identity: TextIdentity(
                        version: item["tokensProjectionVersion"] as? Int, hash: item["tokensTextHash"] as? String)))
        }
        try await Self.verifyTimings(timingsChecks)

        // Nothing is changed yet, and from here on the merge does not suspend. Erasing the library cancels a restore.
        try Task.checkCancellation()
        try LibraryTransaction.run(in: modelContext, changingAudioOf: Array(loadedAssets.keys), save: save) {
            try merge(
                manifestItems, newestRecords: newestRecord.mapValues(\.index), from: contentDir, books: verifiedBooks,
                restoredSources: restoredSources, assets: &loadedAssets, unusedAudio: &unusedAudio,
                into: modelContext, $0)
        }
        committed = true
        for id in staged.keys { books.finish(id) }
    }

    /// Merges the backup's records into the library, as a part of `transaction`.
    /// - Parameters:
    ///   - newestRecords: the index in `manifestItems` of the record to take for each entry.
    ///   - loadedAssets: the texts and audio of the entries to update; what is left was not needed.
    ///   - unusedAudio: gets the audio that was loaded and not taken.
    private func merge(
        _ manifestItems: [[String: Any]], newestRecords: [UUID: Int], from contentDir: URL,
        books verifiedBooks: [UUID: BookDataPayload], restoredSources: Set<UUID>,
        assets loadedAssets: inout [UUID: LoadedAssets], unusedAudio: inout [URL], into modelContext: ModelContext,
        _ transaction: LibraryTransaction
    ) throws {
        let fm = FileManager.default
        func isNewestRecord(_ index: Int, of id: UUID) -> Bool { newestRecords[id] == index }

        let folderDescriptor = FetchDescriptor<Folder>()
        let existingFolders = try modelContext.fetch(folderDescriptor)
        var folderMap = Dictionary(uniqueKeysWithValues: existingFolders.map { ($0.id, $0) })

        let entryDescriptor = FetchDescriptor<Entry>()
        let existingEntries = try modelContext.fetch(entryDescriptor)
        var entryMap = Dictionary(uniqueKeysWithValues: existingEntries.map { ($0.id, $0) })
        let tombstones = Dictionary(
            uniqueKeysWithValues: try modelContext.fetch(FetchDescriptor<Tombstone>()).map { ($0.id, $0) })
        func versions(_ item: [String: Any]) -> (version: Int64, observed: Int64) {
            (
                (item["version"] as? NSNumber)?.int64Value ?? 0,
                (item["observedVersion"] as? NSNumber)?.int64Value ?? 0
            )
        }
        /// A record that was not here keeps the backup's version, so that sync compares it with what was published
        /// before. Restoring what was deleted here is deliberate: its tombstone goes, and the version outranks it, so
        /// that it comes back on the other devices too.
        func takeVersion<Record: Versionable & Orderable>(of item: [String: Any], as new: Record) {
            let saved = versions(item)
            new.version = saved.version
            new.observedVersion = saved.observed
            guard let tombstone = tombstones[new.id] else { return }
            modelContext.delete(tombstone)
            new.version = max(saved.version, tombstone.version) + 1
        }
        /// A record here that took the backup's contents: a local change, which outranks both copies.
        func outrank(_ item: [String: Any], in existing: some Versionable) {
            let saved = versions(item)
            // Also a deletion made elsewhere that waits here, which `observedVersion` holds (`SyncEngine`).
            existing.version = max(existing.version, existing.observedVersion, saved.version, saved.observed) + 1
            existing.observedVersion = existing.version
        }
        /// Entries whose notes may not match their body (body replaced, or notes imported) — re-anchored at the end.
        var entriesToReanchor: Set<UUID> = []

        // 1. Process Folders
        for item in manifestItems where item["type"] as? String == "folder" {
            guard let idString = item["id"] as? String, let id = UUID(uuidString: idString),
                let name = item["name"] as? String,
                let updatedAtTime = item["updatedAt"] as? TimeInterval,
                let continuousPlayback = item["continuousPlayback"] as? Bool
            else { continue }

            let updatedAt = Date(timeIntervalSince1970: updatedAtTime)
            let createdAt = Date(timeIntervalSince1970: item["createdAt"] as? TimeInterval ?? updatedAtTime)
            let sortOrder = item["sortOrder"] as? Int ?? 0
            let iconName = item["iconName"] as? String ?? "folder.fill"
            let coverImageName = item["coverImageName"] as? String

            let applyCover: (Folder, String?) throws -> Void = { folder, cName in
                // The backup was made before the cover came: a sync brings it, unless it is here.
                let awaited = item["awaitedCoverHash"] as? String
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
                if Self.isLater(updatedAtTime, than: existing.updatedAt) {
                    existing.name = name
                    existing.updatedAt = updatedAt
                    existing.sortOrder = sortOrder
                    existing.iconName = iconName
                    outrank(item, in: existing)
                    Self.readBookMetadata(from: item, into: existing)
                    try applyCover(existing, coverImageName)
                }
            } else {
                let newFolder = Folder(
                    id: id, name: name, createdAt: createdAt, updatedAt: updatedAt, sortOrder: sortOrder,
                    iconName: iconName)
                Self.readBookMetadata(from: item, into: newFolder)
                try applyCover(newFolder, coverImageName)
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
                    folder.bookDataHash = item["bookDataHash"] as? String
                } else if restoredSources.contains(id), let manifest = folder.bookManifest {
                    // The device had no source file: the backup's is the one it keeps now.
                    manifest.sourceFileName = BookImportService.sourceFileName
                }
            }
            folderMap[id]?.mergeContinuousPlayback(
                continuousPlayback, updatedAt: Self.date(item["continuousPlaybackUpdatedAt"]))
            folderMap[id]?.mergeLastEntry(
                (item["lastEntryID"] as? String).flatMap(UUID.init), updatedAt: Self.date(item["lastEntryUpdatedAt"]))
            folderMap[id]?.mergeSpeechSettings(Self.speechSettings(from: item["speech"] as? [String: Any]))
        }

        // 2. Process Entries
        for (index, item) in manifestItems.enumerated() where item["type"] as? String == "entry" {
            guard let idString = item["id"] as? String, let id = UUID(uuidString: idString),
                isNewestRecord(index, of: id),
                let title = item["title"] as? String,
                let updatedAtTime = item["updatedAt"] as? TimeInterval
            else { continue }

            let updatedAt = Date(timeIntervalSince1970: updatedAtTime)

            // Loaded only for entries the backup updates. One that was newer here when they were loaded
            // stays as it is, even if a sync deleted it meanwhile; its text was not read. Its position
            // still merges, because positions have their own date.
            guard let assets = loadedAssets.removeValue(forKey: id) else {
                if let existing = entryMap[id] {
                    Self.mergeRestoredPosition(
                        from: item, recordUpdatedAt: updatedAt, recordIsNewer: false, restoredHash: nil,
                        into: existing)
                }
                continue
            }
            let body = assets.body

            let createdAt = Date(timeIntervalSince1970: item["createdAt"] as? TimeInterval ?? updatedAtTime)
            let folderIdString = item["folderId"] as? String ?? ""
            let folderId = UUID(uuidString: folderIdString)
            let sortOrder = item["sortOrder"] as? Int ?? 0

            let targetFolder = folderId.flatMap { folderMap[$0] }

            let deletedRecordings = item["deletedRecordings"] as? [String] ?? []
            var keepsRecording = false

            /// Runs `update` and gives the entry the backup's tokens and audio.
            /// - Parameter audio: the backup's audio, nil when it has none or a recording here stays.
            func applyAssets(to entry: Entry, audio: ImportedAudio?, update: (Entry) -> Void) throws {
                let hasTimings = item["tokens_filename"] is String
                let tokens = hasTimings ? assets.tokens : entry.tokens
                let timingsIdentity = TextIdentity(
                    version: item["tokensProjectionVersion"] as? Int, hash: item["tokensTextHash"] as? String)
                // The timings' identity comes only with the timings; kept timings keep their own.
                func takeTimings(_ entry: Entry) {
                    guard hasTimings else { return }
                    entry.setTimings(
                        tokens, projectionVersion: item["tokensProjectionVersion"] as? Int,
                        textHash: item["tokensTextHash"] as? String, audioHash: item["tokensAudioHash"] as? String)
                }
                // Installed even when the stored hashes match: they don't prove what the local file holds.
                guard let audio, let tokens, let identity = timingsIdentity else {
                    let previousTokens = entry.tokens
                    let backupHash = item["entryAudioHash"] as? String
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
                        entry.fileSize = item["fileSize"] as? Int64
                        entry.audioOrigin = AudioOrigin(jsonObject: item["audio_origin"])
                        entry.localAudioState = .missing
                    }
                    if Self.sameAudio(item, entry) { entry.keepPlaceAsText(previousTimings: previousTokens) }
                    return
                }
                try AudioLibrary.install(
                    audio.url, as: audio.url, in: entry, tokens: tokens, timingsIdentity: identity,
                    text: AudioLibrary.TimedText(identity: identity, length: .max), hash: audio.hash,
                    within: transaction
                ) { entry in
                    entry.audioOrigin = AudioOrigin(jsonObject: item["audio_origin"])
                    update(entry)
                }
            }

            if let existing = entryMap[id] {
                // Imported content is immutable: a chapter with another document keeps its own, and its audio.
                let hasOtherDocument =
                    assets.document != nil && existing.documentHash != nil
                    && existing.documentHash != item["documentHash"] as? String
                let isNewer = Self.isLater(updatedAtTime, than: existing.updatedAt)
                var blocked = false
                switch AudioLibrary.fateOfRecording(
                    of: existing,
                    text: assets.document == nil ? MarkdownProjection.make(body: body) : existing.projection,
                    audioHash: assets.audio?.hash ?? item["entryAudioHash"] as? String,
                    audioIsRecording: assets.audio != nil
                        && AudioOrigin(jsonObject: item["audio_origin"])?.generated == nil,
                    deleted: deletedRecordings)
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
                        existing.title = title
                        existing.mergeDeletedRecordings(deletedRecordings)
                        if let document = assets.document {
                            if documentChanges { existing.setDocument(document) }
                        } else {
                            existing.replaceBody(body)
                        }
                        Self.readContentFields(from: item, into: existing)
                        existing.updatedAt = updatedAt
                        outrank(item, in: existing)
                        existing.folder = targetFolder
                        existing.sortOrder = sortOrder
                        if let hash = audio?.hash {
                            existing.position.dropSecondsThatCannotFollow(to: hash)
                        }
                        Self.mergeRestoredPosition(
                            from: item, recordUpdatedAt: updatedAt, recordIsNewer: true,
                            restoredHash: audio?.hash, into: existing)
                    }
                } else {
                    // A sync made it newer while the files were loading, it holds another document, or the backup's
                    // copy would cost a recording that may be the only one.
                    if let audio = assets.audio { unusedAudio.append(audio.url) }
                    Self.mergeRestoredPosition(
                        from: item, recordUpdatedAt: updatedAt, recordIsNewer: false, restoredHash: nil,
                        into: existing)
                }
            } else {
                let newEntry = Entry(
                    id: id, title: title, body: body, createdAt: createdAt, updatedAt: updatedAt, sortOrder: sortOrder)
                try applyAssets(to: newEntry, audio: assets.audio) { newEntry in
                    takeVersion(of: item, as: newEntry)
                    newEntry.deletedRecordings = deletedRecordings
                    newEntry.folder = targetFolder
                    if let document = assets.document {
                        newEntry.setDocument(document)
                        newEntry.sourceRefs = folderId.flatMap { verifiedBooks[$0]?.sourceRefs[idString] }
                    }
                    Self.readContentFields(from: item, into: newEntry)
                    if newEntry.contentKind == .markdown { newEntry.recordBodyIdentity() }
                    Self.mergeRestoredPosition(
                        from: item, recordUpdatedAt: updatedAt, recordIsNewer: true,
                        restoredHash: assets.audio?.hash, into: newEntry)
                    modelContext.insert(newEntry)
                }
                entryMap[id] = newEntry
            }
        }

        // Dated fields merge by their own date, whether or not the entry itself was restored.
        for (index, item) in manifestItems.enumerated() where item["type"] as? String == "entry" {
            guard let idString = item["id"] as? String, let id = UUID(uuidString: idString),
                isNewestRecord(index, of: id)
            else { continue }
            entryMap[id]?.mergeFinished(
                at: Self.date(item["finishedAt"]), updatedAt: Self.date(item["finishedUpdatedAt"]))
            entryMap[id]?.mergeAudioSource(
                (item["audioSource"] as? String).flatMap(AudioSource.init) ?? .book,
                updatedAt: Self.date(item["audioSourceUpdatedAt"]))
        }

        // The reading place of a book needs its chapter and the chapter's text, so it merges once the entries are in.
        for item in manifestItems where item["type"] as? String == "folder" {
            guard let idString = item["id"] as? String, let id = UUID(uuidString: idString),
                let data = item["readingPlace"] as? [String: Any]
            else { continue }
            folderMap[id]?.mergeReadingPlace(Self.readingPlace(from: data))
        }

        // 3. Process Notes
        let existingNotes = try modelContext.fetch(FetchDescriptor<Note>())
        var noteMap = Dictionary(uniqueKeysWithValues: existingNotes.map { ($0.id, $0) })
        let noteTombstones = try modelContext.fetch(
            FetchDescriptor<Tombstone>(predicate: #Predicate { $0.entityType == "note" }))
        let noteTombstoneMap = Dictionary(uniqueKeysWithValues: noteTombstones.map { ($0.id, $0) })
        for item in manifestItems where item["type"] as? String == "note" {
            guard let idString = item["id"] as? String, let id = UUID(uuidString: idString),
                let entryIdString = item["entryId"] as? String, let entryId = UUID(uuidString: entryIdString),
                let quote = item["quote"] as? String,
                let rangeLocation = item["rangeLocation"] as? Int,
                let rangeLength = item["rangeLength"] as? Int,
                let updatedAtTime = item["updatedAt"] as? TimeInterval
            else { continue }

            let updatedAt = Date(timeIntervalSince1970: updatedAtTime)
            let createdAt = Date(timeIntervalSince1970: item["createdAt"] as? TimeInterval ?? updatedAtTime)
            // Skip notes whose entry wasn't restored and isn't local (e.g. its text file is missing).
            guard entryMap[entryId] != nil else { continue }

            let comment = item["comment"] as? String ?? ""
            let (version, observedVersion) = versions(item)

            if let existing = noteMap[id] {
                if Self.isLater(updatedAtTime, than: existing.updatedAt) {
                    existing.entryId = entryId
                    existing.quote = quote
                    existing.comment = comment
                    existing.rangeLocation = rangeLocation
                    existing.rangeLength = rangeLength
                    existing.projectionVersion = item["projectionVersion"] as? Int
                    existing.renderedTextHash = item["renderedTextHash"] as? String
                    existing.updatedAt = updatedAt
                    outrank(item, in: existing)
                    entriesToReanchor.insert(entryId)
                }
            } else {
                entriesToReanchor.insert(entryId)
                let note = Note(
                    id: id, entryId: entryId, quote: quote, comment: comment,
                    range: NSRange(location: rangeLocation, length: rangeLength),
                    createdAt: createdAt, updatedAt: updatedAt)
                note.projectionVersion = item["projectionVersion"] as? Int
                note.renderedTextHash = item["renderedTextHash"] as? String
                note.version = version
                note.observedVersion = observedVersion
                if let tombstone = noteTombstoneMap[id] {
                    // The note was deleted here; restoring it from a backup is deliberate. Drop the
                    // tombstone and outrank it, so the note comes back on peers too.
                    note.version = max(version, tombstone.version) + 1
                    modelContext.delete(tombstone)
                }
                modelContext.insert(note)
                noteMap[id] = note
            }
        }

        // Imported notes carry ranges from the backed-up body, which may differ from the local one
        // (local body newer); local notes may point into a body the backup just replaced.
        NoteAnchoring.reanchorNotes(ofEntries: entriesToReanchor, in: modelContext)
    }
}
