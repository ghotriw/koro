import Foundation
import Testing

@testable import KoroLibrary

/// Gives the library a place of its own. The tests of a package have no sandbox, so the library must never work out the
/// user's Documents: without this trait a test that uses `LibraryFiles.current` stops the process.
struct TemporaryLibrary: SuiteTrait, TestTrait {
    /// One for the whole run, removed at its end.
    private static let place: LibraryFiles = {
        let root = URL.temporaryDirectory.appending(
            path: "KoroLibraryTests-\(ProcessInfo.processInfo.processIdentifier)", directoryHint: .isDirectory)
        let files = LibraryFiles(documents: root.appending(path: "Documents"), books: root.appending(path: "Books"))
        do {
            try FileManager.default.createDirectory(at: files.documents, withIntermediateDirectories: true)
        } catch {
            fatalError("No place for the library of the tests: \(error)")
        }
        LibraryFiles.use(files)
        atexit {
            try? FileManager.default.removeItem(at: LibraryFiles.current.documents.deletingLastPathComponent())
        }
        return files
    }()

    func prepare(for test: Test) async throws { _ = Self.place }
}

extension Trait where Self == TemporaryLibrary {
    static var temporaryLibrary: Self { Self() }
}
