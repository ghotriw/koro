import Foundation

/// An instant copy of a file that takes no space: an APFS clone, else a hard link. Writers replace these
/// files (`replaceItemAt`) rather than rewrite them in place, so a link keeps the old bytes as well.
public nonisolated enum FileSnapshot {
    public static func make(of source: URL, at destination: URL) throws {
        if clonefile(source.path, destination.path, 0) == 0 { return }
        try FileManager.default.linkItem(at: source, to: destination)
    }
}
