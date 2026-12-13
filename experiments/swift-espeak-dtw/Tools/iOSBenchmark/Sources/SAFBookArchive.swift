import Foundation
import SpeechAlignmentCore

/// Creates the ZIP archive format consumed by Koro's SAF book importer.
public enum SAFBookArchive {
    public static func create(from folderURL: URL, to archiveURL: URL) throws {
        guard folderURL.standardizedFileURL != archiveURL.standardizedFileURL else {
            throw AlignmentError.invalidInput("Book folder and archive paths must be different")
        }
        try FileManager.default.createDirectory(at: archiveURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: archiveURL)

        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var copyError: Error?
        coordinator.coordinate(readingItemAt: folderURL, options: .forUploading, error: &coordinationError) { zipURL in
            do {
                try FileManager.default.copyItem(at: zipURL, to: archiveURL)
            } catch {
                copyError = error
            }
        }
        if let copyError { throw copyError }
        if let coordinationError { throw coordinationError }
        guard FileManager.default.fileExists(atPath: archiveURL.path) else {
            throw AlignmentError.invalidInput("The system did not create a book ZIP archive")
        }
    }
}
