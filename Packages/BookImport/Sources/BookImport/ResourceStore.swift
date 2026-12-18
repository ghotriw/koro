import Foundation

/// Resources of one book: each source path is read once and gets a book-local ID.
final class ResourceStore {
    private let archive: EPUBArchive
    private let mediaTypes: [String: String]
    private let unreadable: Set<String>
    private(set) var resources: [Resource] = []
    private var ids: [String: ResourceID] = [:]
    /// IDs handed out for files that are not in the archive or cannot be read.
    private(set) var missing: [ResourceID: String] = [:]

    /// `mediaTypes` are the manifest's, by path. `unreadable` are paths the book encrypts.
    init(archive: EPUBArchive, mediaTypes: [String: String], unreadable: Set<String>) {
        self.archive = archive
        self.mediaTypes = mediaTypes
        self.unreadable = unreadable
    }

    /// The ID of the file at `path`. The ID exists even when the file is missing: the image node keeps its alt text.
    func register(_ path: String, report: inout ImportReport, from source: String?) throws -> ResourceID {
        if let id = ids[path] { return id }
        let id = "r\(ids.count + 1)"
        ids[path] = id
        if unreadable.contains(path) {
            missing[id] = path
            report.add(.loss, .missingResource, path: source, "\(path) is encrypted")
        } else if archive.contains(path) {
            do {
                // Hashed while it streams; the bytes are taken out again when the app saves the book.
                let hash = try archive.sha256(of: path)
                resources.append(Resource(id: id, mediaType: mediaType(of: path), hash: hash, path: path))
            } catch let error as ImportError {
                if case .archiveTooLarge = error { throw error }
                missing[id] = path
                report.add(
                    .warning, .missingResource, path: source, "\(path) cannot be read: \(error.localizedDescription)")
            }
        } else {
            missing[id] = path
            report.add(.warning, .missingResource, path: source, "\(path) is not in the archive")
        }
        return id
    }

    private func mediaType(of path: String) -> String {
        if let declared = mediaTypes[path], !declared.isEmpty { return declared }
        switch (path as NSString).pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "webp": return "image/webp"
        default: return "application/octet-stream"
        }
    }
}
