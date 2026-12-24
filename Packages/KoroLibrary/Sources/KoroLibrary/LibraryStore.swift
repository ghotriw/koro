import Foundation
import SQLite3
import SwiftData
import Synchronization
import UniformTypeIdentifiers

/// The models of the library's store. A model added here is an incompatible change: raise `FormatVersions.store`.
public nonisolated enum LibrarySchema {
    public static let models: [any PersistentModel.Type] = [
        Folder.self, Entry.self, Tombstone.self, Note.self, BookManifest.self, EntryContent.self,
        ChosenAudioFile.self, AudioJob.self,
    ]
}

/// What to do at launch with the store on disk, decided from facts alone.
public nonisolated enum StoreLaunchPlan: Equatable, Sendable {
    /// The store has the current format, or an empty place: open it.
    case open
    /// A store of another format exists. Nothing happens until the user confirms.
    case askBeforeRecreating
    /// No store and no record: a first launch. Open, then record the format.
    case createFresh

    /// - Parameter layout: what a read-only look at the existing store file found. A record of another format is
    ///   final. A record of this format is trusted unless the tables of the format are missing, as after an older
    ///   build opened the store and migrated it to its own schema. Without a record (lost, or never written because
    ///   the process ended between creating the store and recording it) the tables decide. A file that cannot be
    ///   read is not judged by its layout: with a record it is opened and its error shown; without one the user is
    ///   asked.
    static func plan(
        storeExists: Bool, recordedFormat: Int?, currentFormat: Int, layout: StoreLayout = .current
    ) -> StoreLaunchPlan {
        guard storeExists else { return recordedFormat == currentFormat ? .open : .createFresh }
        switch recordedFormat {
        case currentFormat: return layout == .other ? .askBeforeRecreating : .open
        case nil: return layout == .current ? .open : .askBeforeRecreating
        default: return .askBeforeRecreating
        }
    }
}

/// What the tables of a store file say about its format.
nonisolated enum StoreLayout: Equatable {
    /// The tables only the current format has are there.
    case current
    /// Readable, without them.
    case other
    case unreadable
}

/// The files of the library outside the store: audio, covers and the books' directories. The only place that knows
/// where they are. Models and settings are not among them.
public nonisolated struct LibraryFiles: Sendable {
    /// Those of the library in use. There is no default: files are deleted there, and only the app may take the user's own
    /// Documents.
    public static var current: LibraryFiles {
        guard let files = chosen.withLock({ $0 }) else {
            fatalError("LibraryFiles.use(_:) must be called before the library is used")
        }
        return files
    }
    private static let chosen = Mutex<LibraryFiles?>(nil)

    /// Called once, before anything of the library.
    public static func use(_ files: LibraryFiles) { chosen.withLock { $0 = files } }

    public var documents: URL
    public var books: URL

    public init(documents: URL, books: URL) {
        self.documents = documents
        self.books = books
    }
    /// The entries' audio, directly in Documents.
    public var audio: URL { documents }
    public var covers: URL { documents.appending(path: Self.coversName, directoryHint: .isDirectory) }
    /// The copies of the files chosen for chapters, next to the books' directory.
    var audioJobs: URL {
        books.deletingLastPathComponent().appending(path: "AudioJobs", directoryHint: .isDirectory)
    }
    private static let coversName = "Covers"

    /// Removes the library's audio (any audio file directly in Documents, and any file named like the library names
    /// its own: by an entry's UUID, or `tts-…`), the covers and the books' directory, leaving other files, the
    /// downloaded models and the settings alone. Attempts everything, then reports the first failure.
    public func removeAll() throws {
        let fm = FileManager.default
        var firstError: Error?
        func remove(_ url: URL) {
            do { try fm.removeItem(at: url) } catch { firstError = firstError ?? error }
        }
        let contents = (try? fm.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil)) ?? []
        for url in contents {
            let name = url.lastPathComponent
            let type = UTType(filenameExtension: url.pathExtension)
            if name == Self.coversName || type?.conforms(to: .audio) == true || Self.isNamedByLibrary(name) {
                remove(url)
            }
        }
        if fm.fileExists(atPath: books.path) { remove(books) }
        if fm.fileExists(atPath: audioJobs.path) { remove(audioJobs) }
        if let firstError { throw firstError }
    }
}

nonisolated extension LibraryFiles {
    /// Audio is saved as `<UUID>.<extension>` (alignment, restore, import), `<entry ID>-<hash>.<extension>` (sync) or `tts-<entry ID>-<new ID>.m4a`.
    fileprivate static func isNamedByLibrary(_ name: String) -> Bool {
        name.hasPrefix("tts-") || UUID(uuidString: String(name.prefix(36))) != nil
    }
}

/// Opens the library's store, and recreates it only when the user has confirmed an incompatible format.
/// A store that fails to open is reported, never deleted.
public nonisolated struct LibraryStore: Sendable {
    public let url: URL
    public let format: Int
    public let files: LibraryFiles

    public init(url: URL, format: Int = FormatVersions.store, files: LibraryFiles) {
        self.url = url
        self.format = format
        self.files = files
    }

    /// The store's files: the database and its write-ahead log.
    private var storeFiles: [URL] {
        [
            url, URL(fileURLWithPath: url.path + "-shm"), URL(fileURLWithPath: url.path + "-wal"),
            // SwiftData's support directory next to the store, if it made one.
            url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent)_SUPPORT"),
        ]
    }

    /// Names the format the store on disk was made in.
    private var formatRecord: URL { url.deletingLastPathComponent().appending(path: "koro-store-format") }

    var recordedFormat: Int? {
        (try? String(contentsOf: formatRecord, encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    public var plan: StoreLaunchPlan {
        let exists = FileManager.default.fileExists(atPath: url.path)
        return StoreLaunchPlan.plan(
            storeExists: exists, recordedFormat: recordedFormat, currentFormat: format,
            layout: exists ? layout : .current)
    }

    /// Looks at the store file read-only for the tables only the current format has (`BookManifest` and
    /// `EntryContent`), without opening it through SwiftData, which would change an old store. Valid for format 1; a
    /// later format needs its own distinguishing table.
    var layout: StoreLayout {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return .unreadable
        }
        defer { sqlite3_close(db) }
        // A store another connection is still closing is busy for a moment, not unreadable.
        sqlite3_busy_timeout(db, 1000)
        var statement: OpaquePointer?
        let query =
            "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name IN ('ZBOOKMANIFEST', 'ZENTRYCONTENT')"
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { return .unreadable }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return .unreadable }
        return sqlite3_column_int(statement, 0) == 2 ? .current : .other
    }

    /// Opens the store as it is. The format is recorded before a store that does not exist is created, so a
    /// failure between the two steps leaves a record and no store, never a store the next launch would doubt.
    /// Throws when it cannot open; removes nothing.
    public func open() throws -> ModelContainer {
        if recordedFormat != format, plan != .askBeforeRecreating { try recordFormat() }
        return try ModelContainer(for: Schema(LibrarySchema.models), configurations: ModelConfiguration(url: url))
    }

    /// Deletes the store's files and the library's files (audio, covers, books), then opens an empty store. Only
    /// after the user confirmed; never called on an error. The record comes before the new store.
    public func recreate() throws -> ModelContainer {
        for file in storeFiles where FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
        try files.removeAll()
        try recordFormat()
        return try ModelContainer(for: Schema(LibrarySchema.models), configurations: ModelConfiguration(url: url))
    }

    private func recordFormat() throws {
        try FileManager.default.createDirectory(
            at: formatRecord.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("\(format)\n".utf8).write(to: formatRecord, options: .atomic)
    }
}
