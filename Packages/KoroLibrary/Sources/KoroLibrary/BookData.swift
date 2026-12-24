import Foundation
import SwiftData

/// What a book is apart from its chapters' documents and its files: the shared part of its `BookManifest`, with the
/// chapters' source references. It travels as one resource in sync and as one file in a backup, named by its hash
/// (`Folder.bookDataHash`). The source file is not part of it: it stays where it was imported, and
/// `sourceFileName` is local.
public nonisolated struct BookDataPayload: Codable, Equatable, Sendable {
    public var contents: [BookContentsItem]
    public var resources: [BookResourceRef]
    public var sourceFormat: String?
    public var sourceHash: String?
    public var importerVersion: Int
    /// A chapter's `Entry.sourceRefs` by the entry's ID.
    public var sourceRefs: [String: Data]

    public init(
        contents: [BookContentsItem], resources: [BookResourceRef], sourceFormat: String? = nil,
        sourceHash: String? = nil, importerVersion: Int, sourceRefs: [String: Data]
    ) {
        self.contents = contents
        self.resources = resources
        self.sourceFormat = sourceFormat
        self.sourceHash = sourceHash
        self.importerVersion = importerVersion
        self.sourceRefs = sourceRefs
    }

    /// Fixed key order, so the same book encodes to the same bytes on every device and the hash can be compared.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public var hash: String { get throws { FileHashing.sha256(data: try encoded()) } }

    public static func decode(_ data: Data, expectedHash: String) throws -> BookDataPayload {
        guard FileHashing.sha256(data: data) == expectedHash else { throw BookSyncError.hashMismatch("book data") }
        return try JSONDecoder().decode(BookDataPayload.self, from: data)
    }

    /// The chapters the contents point to.
    public var chapterIDs: Set<UUID> {
        func ids(_ items: [BookContentsItem]) -> Set<UUID> {
            items.reduce(into: Set<UUID>()) { result, item in
                if let id = item.entryID { result.insert(id) }
                result.formUnion(ids(item.children))
            }
        }
        return ids(contents)
    }

    /// Every resource is named by a hash that is a file name: 64 hexadecimal digits, nothing that leads elsewhere.
    public var resourceHashesAreFileNames: Bool {
        resources.allSatisfy { Self.isFileNameHash($0.hash) }
    }

    static func isFileNameHash(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }
}

public nonisolated enum BookSyncError: Error, LocalizedError, Equatable {
    case hashMismatch(String)
    case invalid(String)

    public var errorDescription: String? {
        switch self {
        case .hashMismatch(let what): "The \(what) does not match its hash."
        case .invalid(let what): "The \(what) is not valid."
        }
    }
}

@MainActor
extension Folder {
    /// The book's shared data as stored now. Nil for a folder without an imported book.
    public func bookDataPayload() throws -> BookDataPayload? {
        guard let manifest = bookManifest else { return nil }
        let decoder = JSONDecoder()
        var refs: [String: Data] = [:]
        for entry in entries {
            if let data = entry.sourceRefs { refs[entry.id.uuidString] = data }
        }
        return BookDataPayload(
            contents: try manifest.contents.map { try decoder.decode([BookContentsItem].self, from: $0) } ?? [],
            resources: try manifest.resources.map { try decoder.decode([BookResourceRef].self, from: $0) } ?? [],
            sourceFormat: manifest.sourceFormat, sourceHash: manifest.sourceHash,
            importerVersion: manifest.importerVersion, sourceRefs: refs)
    }

    /// The manifest of a book that arrived: shared data only, and no source file.
    public static func manifest(of payload: BookDataPayload) throws -> BookManifest {
        BookManifest(
            contents: try JSONEncoder().encode(payload.contents),
            resources: try JSONEncoder().encode(payload.resources),
            sourceFormat: payload.sourceFormat, sourceHash: payload.sourceHash, sourceFileName: nil,
            importerVersion: payload.importerVersion)
    }
}

nonisolated extension BookStorage {
    /// Puts the files of a book that arrived in `Books/Staging/<folder ID>/` under the names given (a resource's
    /// hash, or the source file's name), skipping what the book has already. The caller has checked every file
    /// against its hash and renames the directory with `finish` once the book is saved. Returns the files it made;
    /// removes them and throws when it cannot make one.
    @discardableResult
    public func stage(_ files: [String: URL], of folderID: UUID) throws -> [URL] {
        let fm = FileManager.default
        let directory = stagingDirectory(of: folderID)
        let existed = fm.fileExists(atPath: directory.path)
        var made: [URL] = []
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            for (name, url) in files where file(named: name, of: folderID) == nil {
                let destination = directory.appending(path: name)
                try fm.copyItem(at: url, to: destination)
                made.append(destination)
            }
        } catch {
            unstage(made, of: folderID, directoryExisted: existed)
            throw error
        }
        return made
    }

    /// Removes files `stage` made, and the directory when it made that too and nothing else is in it.
    public func unstage(_ made: [URL], of folderID: UUID, directoryExisted: Bool = true) {
        let fm = FileManager.default
        for url in made { try? fm.removeItem(at: url) }
        let directory = stagingDirectory(of: folderID)
        if !directoryExisted || ((try? fm.contentsOfDirectory(atPath: directory.path))?.isEmpty ?? false) {
            try? fm.removeItem(at: directory)
        }
    }

    /// After the save of a book that arrived: its staged files become the book's directory. When the directory
    /// exists already (a book that gained files) they join it, and nothing there is replaced. A failure leaves the
    /// files in staging, where the book reads them and the next launch finishes the move.
    public func finish(_ folderID: UUID) {
        let fm = FileManager.default
        let staged = stagingDirectory(of: folderID)
        guard fm.fileExists(atPath: staged.path) else { return }
        let destination = directory(of: folderID)
        if !fm.fileExists(atPath: destination.path) {
            try? Self.move(staged, destination)
            return
        }
        try? join(staged, into: destination)
    }

    /// Moves the files of `staged` that `destination` lacks and `accepts` lets through, then removes `staged`.
    /// Throws, with the files that did not move still in `staged`, when one cannot be checked or moved.
    public func join(
        _ staged: URL, into destination: URL, accepts: (URL) throws -> Bool = { _ in true },
        move: (URL, URL) throws -> Void = Self.move
    ) throws {
        let fm = FileManager.default
        for url in try fm.contentsOfDirectory(at: staged, includingPropertiesForKeys: nil) {
            let target = destination.appending(path: url.lastPathComponent)
            if !fm.fileExists(atPath: target.path), try accepts(url) { try move(url, target) }
        }
        try? fm.removeItem(at: staged)
    }
}

nonisolated extension Entry {
    /// Replaces the chapter's document, keeping its word timings.
    public func setDocument(_ data: Data) {
        if let content {
            content.document = data
        } else {
            content = EntryContent(document: data)
        }
    }
}
