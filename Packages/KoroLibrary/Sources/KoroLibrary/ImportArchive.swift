import Foundation

/// Files named by the manifest of an imported ZIP or backup.
public nonisolated enum ImportArchive {
    /// The file `name` in the unpacked `archive`, or in its `folder`. A crafted name such as `../..` would
    /// otherwise reach the app's own files, so anything that leads outside throws. So does a symbolic link:
    /// moved out of the archive, it would point at nothing.
    public static func file(_ name: String, in archive: URL, folder: String? = nil) throws -> URL {
        let url = (folder.map { archive.appendingPathComponent($0) } ?? archive).appendingPathComponent(name)
        // Compared with the archive, not the folder: the folder itself may be a link.
        let root = archive.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let components = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard !name.isEmpty, !name.split(separator: "/").contains(".."), components.count > root.count,
            components.starts(with: root),
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
                != .typeSymbolicLink
        else {
            throw NSError(domain: "Import", code: 4, userInfo: [NSLocalizedDescriptionKey: "Invalid file path"])
        }
        return url
    }
}
