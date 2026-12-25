import BookImport
import Foundation
import SwiftData

/// The files of a backup that the library may take, prepared before anything in it changes: books' files in staging, the
/// audio still in the unpacked archive, texts in memory. Nothing is put beside the library's own audio until the merge, so
/// a restore that is cut off leaves nothing there.
@MainActor
final class BackupStaging {
    /// What an entry gets from the backup.
    nonisolated struct Contents: Sendable {
        let body: String
        /// A chapter's document.
        let document: Data?
        let tokens: Data?
        var audio: Audio?

        nonisolated struct Audio: Sendable {
            /// In the unpacked archive.
            let url: URL
            let hash: String
        }
    }

    private let storage: BookStorage
    /// Books whose source file comes from the backup.
    private(set) var restoredSources: Set<UUID> = []
    /// Only of the entries the backup updates.
    private var contents: [UUID: Contents] = [:]
    private var bookFiles: [UUID: [URL]] = [:]

    init(books storage: BookStorage) { self.storage = storage }

    var entries: [UUID] { Array(contents.keys) }

    /// Hands over the entry's contents.
    func takeContents(of entry: UUID) -> Contents? { contents.removeValue(forKey: entry) }

    // MARK: - Preparing

    func prepare(_ archive: BackupArchive, for context: ModelContext) async throws {
        try await prepareBooks(of: archive, for: context)
        // Only what the backup will update: entries missing here, or older here than in the backup.
        let updatedAt = Dictionary(
            uniqueKeysWithValues: try context.fetch(FetchDescriptor<Entry>()).map { ($0.id, $0.updatedAt) })
        contents = try await Self.load(
            archive.manifest.entries.filter { entry in updatedAt[entry.id].map { entry.updatedAt > $0 } ?? true },
            from: archive)
    }

    /// The files of the books this device lacks go to staging, outside the library. What the device has is never
    /// replaced: its source file stays whatever the backup holds.
    private func prepareBooks(of archive: BackupArchive, for context: ModelContext) async throws {
        let sources = Dictionary(
            uniqueKeysWithValues: try context.fetch(FetchDescriptor<Folder>()).map {
                ($0.id, $0.bookManifest?.sourceFileName)
            })
        var plan: [UUID: [String: URL]] = [:]
        for folder in archive.manifest.folders {
            guard let book = archive.books[folder.id] else { continue }
            var files: [String: URL] = [:]
            for hash in Set(book.resources.map(\.hash)) { files[hash] = archive.resource(hash, of: folder.id) }
            let hasSource = (sources[folder.id] ?? nil).flatMap { storage.file(named: $0, of: folder.id) } != nil
            if !hasSource, let source = archive.bookSource(of: folder) {
                files[BookImportService.sourceFileName] = source
                restoredSources.insert(folder.id)
            }
            plan[folder.id] = files
        }
        bookFiles = try await Self.stage(plan, in: storage)
    }

    @concurrent
    private nonisolated static func stage(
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

    /// Reads the entries' files. What cannot be read fails the restore before the library is touched: the entry would
    /// otherwise keep audio that does not match its new text and timings, and as the newer copy it would never be restored
    /// again.
    @concurrent
    private nonisolated static func load(
        _ entries: [BackupManifest.EntryItem], from archive: BackupArchive
    ) async throws -> [UUID: Contents] {
        var loaded: [UUID: Contents] = [:]
        for entry in entries {
            let document = try archive.document(of: entry).map { try Data(contentsOf: $0) }
            var contents = Contents(
                body: document == nil
                    ? try archive.text(of: entry).map { try String(contentsOf: $0, encoding: .utf8) } ?? "" : "",
                document: document, tokens: try archive.timings(of: entry).map { try Data(contentsOf: $0) })
            if let audio = archive.audio(of: entry) {
                contents.audio = Contents.Audio(url: audio, hash: try FileHashing.sha256(url: audio))
            }
            try checkTimings(of: contents, for: entry)
            loaded[entry.id] = contents
        }
        return loaded
    }

    /// Audio is restored only with the word timings of its text, like audio from any other source.
    private nonisolated static func checkTimings(
        of contents: Contents, for entry: BackupManifest.EntryItem
    ) throws {
        guard let hash = contents.audio?.hash ?? entry.audioHash else { return }
        do {
            let projection =
                try contents.document.map { try DocumentCodec.decode($0).projection() }
                ?? MarkdownProjection.make(body: contents.body)
            guard entry.tokensAudioHash == hash else { throw AudioLibrary.UnusableTimings.noWords }
            try AudioLibrary.requireUsable(
                contents.tokens,
                identity: TextIdentity(version: entry.tokensProjectionVersion, hash: entry.tokensTextHash),
                for: AudioLibrary.TimedText(projection))
        } catch {
            throw BackupArchive.refusal("the audio of \"\(entry.title)\" has no word timings that fit its text.")
        }
    }

    // MARK: - Finishing

    /// Puts the books' files in place, or removes them if the restore was not stored. The rest goes with the archive.
    func finish(isStored: Bool) {
        for (id, files) in bookFiles {
            if isStored { storage.finish(id) } else { storage.unstage(files, of: id) }
        }
        (bookFiles, contents) = ([:], [:])
    }

    @concurrent
    nonisolated static func remove(_ files: [URL]) async {
        for file in files { try? FileManager.default.removeItem(at: file) }
    }
}
