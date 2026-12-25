import Foundation

/// Folders for large files of one use: a backup being made, an archive to share, a backup being restored. They are all in
/// one place, so that a launch can remove what an earlier run had no time to.
public nonisolated enum ScratchFolder {
    private static var root: URL {
        FileManager.default.temporaryDirectory.appending(path: "KoroScratch", directoryHint: .isDirectory)
    }

    /// A new empty folder.
    public static func make() throws -> URL {
        let folder = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Removes the folder from `make` that `file` is directly in. A file from anywhere else is left alone.
    public static func remove(containing file: URL) {
        let folder = file.deletingLastPathComponent()
        guard folder.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path else {
            return
        }
        try? FileManager.default.removeItem(at: folder)
    }

    /// At launch, before anything makes a folder.
    public static func removeAll() { try? FileManager.default.removeItem(at: root) }
}
