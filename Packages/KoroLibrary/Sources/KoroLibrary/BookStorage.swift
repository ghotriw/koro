import Foundation
import SwiftData

/// Where the books' files live: `Books/<folder ID>/` holds a book's resources (files named by their hash) and its
/// source file; `Books/Staging/<folder ID>/` holds an import that has not finished. See "Import on disk" in
/// docs/books-library.md.
public nonisolated struct BookStorage: Sendable {
    public var root: URL

    public init(root: URL = LibraryFiles.current.books) {
        self.root = root
    }

    public var staging: URL { root.appending(path: "Staging", directoryHint: .isDirectory) }

    public func directory(of folderID: UUID) -> URL {
        root.appending(path: folderID.uuidString, directoryHint: .isDirectory)
    }

    public func stagingDirectory(of folderID: UUID) -> URL {
        staging.appending(path: folderID.uuidString, directoryHint: .isDirectory)
    }

    /// The file of a resource or the source: in the book's directory, or while the rename of an import that
    /// committed has not succeeded, in its staging directory. Nil when neither has it.
    public func file(named name: String, of folderID: UUID) -> URL? {
        for directory in [directory(of: folderID), stagingDirectory(of: folderID)] {
            let url = directory.appending(path: name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    /// Removes everything the book owns on disk. Only the two directories named by the folder's ID.
    public func removeFiles(of folderID: UUID) {
        for url in [directory(of: folderID), stagingDirectory(of: folderID)] {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// What launch did to the staging directories.
public nonisolated struct StagingResolution: Equatable, Sendable {
    /// Imports that had committed: their directories were renamed to the book's own.
    public var completed: [UUID] = []
    /// Directories of imports that never committed, removed.
    public var removed: [String] = []
    /// Imports that committed whose rename failed again. They stay in staging, and the book reads from there.
    public var failed: [UUID] = []
}

nonisolated extension BookStorage {
    /// Resolves every staging directory. Call only after the store has opened: a folder with the directory's name
    /// means the import committed and the rename is finished; without one the import never committed and the
    /// directory is removed. Nothing outside `Staging/` is touched, and nothing is removed when the store cannot be
    /// asked.
    @MainActor
    @discardableResult
    public func resolveStaging(in context: ModelContext, move: (URL, URL) throws -> Void = Self.move) throws
        -> StagingResolution
    {
        let fm = FileManager.default
        guard fm.fileExists(atPath: staging.path) else { return StagingResolution() }
        // Asked before anything is removed: a failing store ends here with every directory in place.
        let committed = Dictionary(
            try context.fetch(FetchDescriptor<Folder>()).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = StagingResolution()
        for url in try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) {
            let name = url.lastPathComponent
            guard let id = UUID(uuidString: name), id.uuidString == name, let folder = committed[id] else {
                try? fm.removeItem(at: url)
                result.removed.append(name)
                continue
            }
            let destination = directory(of: id)
            do {
                if fm.fileExists(atPath: destination.path) {
                    // A restore gave the book files it lacked and was cut off before or after its save: those the
                    // book names join it, if they were copied whole. Nothing there is replaced.
                    let manifest = folder.bookManifest
                    let resources = try manifest?.resources.map {
                        try JSONDecoder().decode([BookResourceRef].self, from: $0)
                    }
                    let hashes = Set((resources ?? []).map(\.hash))
                    try join(
                        url, into: destination,
                        accepts: { file in
                            let name = file.lastPathComponent
                            let expected = name == manifest?.sourceFileName ? manifest?.sourceHash : name
                            guard let expected, expected != name || hashes.contains(name) else { return false }
                            // A file that cannot be read now is not a wrong one: the error keeps staging for the next launch.
                            return try FileHashing.sha256(url: file) == expected
                        }, move: move)
                } else {
                    try move(url, destination)
                }
                result.completed.append(id)
            } catch {
                result.failed.append(id)
            }
        }
        return result
    }

    public static func move(_ source: URL, _ destination: URL) throws {
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: source, to: destination)
    }
}
