import Foundation
import SwiftData

/// Where the books' files live: `Books/<folder ID>/` holds a book's resources (files named by their hash) and its
/// source file; `Books/Staging/<folder ID>/` holds an import that has not finished. See "Import on disk" in
/// docs/books-library.md.
nonisolated struct BookStorage: Sendable {
    var root: URL

    init(root: URL = LibraryFiles().books) {
        self.root = root
    }

    var staging: URL { root.appending(path: "Staging", directoryHint: .isDirectory) }

    func directory(of folderID: UUID) -> URL {
        root.appending(path: folderID.uuidString, directoryHint: .isDirectory)
    }

    func stagingDirectory(of folderID: UUID) -> URL {
        staging.appending(path: folderID.uuidString, directoryHint: .isDirectory)
    }

    /// The file of a resource or the source: in the book's directory, or while the rename of an import that
    /// committed has not succeeded, in its staging directory. Nil when neither has it.
    func file(named name: String, of folderID: UUID) -> URL? {
        for directory in [directory(of: folderID), stagingDirectory(of: folderID)] {
            let url = directory.appending(path: name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    /// Removes everything the book owns on disk. Only the two directories named by the folder's ID.
    func removeFiles(of folderID: UUID) {
        for url in [directory(of: folderID), stagingDirectory(of: folderID)] {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// What launch did to the staging directories.
nonisolated struct StagingResolution: Equatable {
    /// Imports that had committed: their directories were renamed to the book's own.
    var completed: [UUID] = []
    /// Directories of imports that never committed, removed.
    var removed: [String] = []
    /// Imports that committed whose rename failed again. They stay in staging, and the book reads from there.
    var failed: [UUID] = []
}

nonisolated extension BookStorage {
    /// Resolves every staging directory. Call only after the store has opened: a folder with the directory's name
    /// means the import committed and the rename is finished; without one the import never committed and the
    /// directory is removed. Nothing outside `Staging/` is touched, and nothing is removed when the store cannot be
    /// asked.
    @MainActor
    @discardableResult
    func resolveStaging(in context: ModelContext, move: (URL, URL) throws -> Void = Self.move) throws
        -> StagingResolution
    {
        let fm = FileManager.default
        guard fm.fileExists(atPath: staging.path) else { return StagingResolution() }
        // Asked before anything is removed: a failing store ends here with every directory in place.
        let committed = Set(try context.fetch(FetchDescriptor<Folder>()).map(\.id))
        var result = StagingResolution()
        for url in try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) {
            let name = url.lastPathComponent
            guard let id = UUID(uuidString: name), id.uuidString == name, committed.contains(id) else {
                try? fm.removeItem(at: url)
                result.removed.append(name)
                continue
            }
            let destination = directory(of: id)
            if fm.fileExists(atPath: destination.path) {
                // Two directories of one book: the finished one stays, and the import's leftovers are not needed.
                try? fm.removeItem(at: url)
                result.completed.append(id)
                continue
            }
            do {
                try move(url, destination)
                result.completed.append(id)
            } catch {
                result.failed.append(id)
            }
        }
        return result
    }

    static func move(_ source: URL, _ destination: URL) throws {
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: source, to: destination)
    }
}
