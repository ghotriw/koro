import CryptoKit
import Foundation
import ZIPFoundation

/// Paths inside an archive: relative, `/`-separated, without `.` and `..`.
enum ArchivePath {
    /// Collapses `.` and `..`. `nil` for a path that leaves the archive, is absolute or holds a NUL.
    static func normalize(_ path: String) -> String? {
        if path.utf8.contains(0) { return nil }
        let unified = path.replacingOccurrences(of: "\\", with: "/")
        if unified.hasPrefix("/") { return nil }
        if let colon = unified.firstIndex(of: ":"), !unified[..<colon].contains("/"), unified[..<colon].count == 1 {
            return nil  // a drive letter
        }
        var parts: [Substring] = []
        for part in unified.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if parts.isEmpty { return nil }
                parts.removeLast()
            } else {
                parts.append(part)
            }
        }
        return parts.joined(separator: "/")
    }

    static func directory(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    /// A reference found in `file` (a path of the archive), split into a normalized path and a fragment.
    /// `path` is `nil` when the reference leaves the archive; it is empty for a fragment-only reference.
    struct Reference {
        var path: String?
        var fragment: String?
        var escapes: Bool
    }

    static func resolve(_ href: String, from file: String) -> Reference {
        var rest = Substring(href.trimmingCharacters(in: .whitespacesAndNewlines))
        var fragment: String?
        if let hash = rest.firstIndex(of: "#") {
            let raw = String(rest[rest.index(after: hash)...])
            fragment = raw.removingPercentEncoding ?? raw
            rest = rest[..<hash]
        }
        if let query = rest.firstIndex(of: "?") { rest = rest[..<query] }
        if rest.isEmpty { return Reference(path: file, fragment: fragment, escapes: false) }
        let decoded = String(rest).removingPercentEncoding ?? String(rest)
        let directory = directory(of: file)
        let joined =
            decoded.hasPrefix("/")
            ? String(decoded.dropFirst()) : (directory.isEmpty ? decoded : directory + "/" + decoded)
        guard let normalized = normalize(joined) else { return Reference(path: nil, fragment: fragment, escapes: true) }
        return Reference(path: normalized, fragment: fragment, escapes: false)
    }
}

/// A read-only view of an EPUB archive. It never writes to disk: entries are read into memory, counted against the
/// limits as they are read, so a declared size that lies cannot defeat them.
final class EPUBArchive {
    let limits: ImportLimits
    private let archive: Archive
    private var entries: [String: Entry] = [:]
    private var bytesRead = 0

    init(url: URL, limits: ImportLimits) throws {
        self.limits = limits
        do {
            archive = try Archive(url: url, accessMode: .read)
        } catch {
            throw ImportError.unreadableArchive("\(error)")
        }
        var declared: UInt64 = 0
        var count = 0
        for entry in archive {
            count += 1
            if count > limits.maxEntryCount {
                throw ImportError.archiveTooLarge("more than \(limits.maxEntryCount) entries")
            }
            guard let path = ArchivePath.normalize(entry.path) else { throw ImportError.unsafePath(entry.path) }
            guard entry.type == .file else { continue }
            if entry.uncompressedSize > UInt64(limits.maxEntryBytes) {
                throw ImportError.archiveTooLarge("\(entry.path) declares \(entry.uncompressedSize) bytes")
            }
            declared += entry.uncompressedSize
            if declared > UInt64(limits.maxTotalBytes) {
                throw ImportError.archiveTooLarge("the entries declare more than \(limits.maxTotalBytes) bytes")
            }
            entries[path.precomposedStringWithCanonicalMapping] = entry
        }
        if count == 0 { throw ImportError.unreadableArchive("the archive is empty") }
    }

    func contains(_ path: String) -> Bool { entries[path.precomposedStringWithCanonicalMapping] != nil }

    var paths: [String] { entries.keys.sorted() }

    /// The bytes of one file. Stops as soon as the limits are exceeded.
    func read(_ path: String) throws -> Data {
        guard let entry = entries[path.precomposedStringWithCanonicalMapping] else {
            throw ImportError.missingFile(path)
        }
        var data = Data()
        data.reserveCapacity(Int(min(entry.uncompressedSize, 1 << 20)))
        do {
            _ = try archive.extract(entry, bufferSize: 64 * 1024, skipCRC32: false) { chunk in
                if data.count + chunk.count > self.limits.maxEntryBytes
                    || self.bytesRead + data.count + chunk.count > self.limits.maxTotalBytes
                {
                    throw ImportError.archiveTooLarge("\(path) unpacks to more than the import allows")
                }
                data.append(chunk)
            }
        } catch let error as ImportError {
            throw error
        } catch {
            throw ImportError.unreadableArchive("\(path): \(error)")
        }
        bytesRead += data.count
        return data
    }

    /// The hash of one file, computed while it streams: nothing of it stays in memory. Counted against the limits
    /// like `read`.
    func sha256(of path: String) throws -> String {
        var hasher = SHA256()
        var size = 0
        try stream(path) { chunk in
            if size + chunk.count > self.limits.maxEntryBytes
                || self.bytesRead + size + chunk.count > self.limits.maxTotalBytes
            {
                throw ImportError.archiveTooLarge("\(path) unpacks to more than the import allows")
            }
            size += chunk.count
            hasher.update(data: chunk)
        }
        bytesRead += size
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Writes one file to `url` and returns the hash of the bytes written. Not counted again: `sha256(of:)` counted
    /// them when the book was imported. The size of one entry stays limited.
    func extract(_ path: String, to url: URL) throws -> String {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var size = 0
        try stream(path) { chunk in
            size += chunk.count
            if size > self.limits.maxEntryBytes {
                throw ImportError.archiveTooLarge("\(path) unpacks to more than the import allows")
            }
            hasher.update(data: chunk)
            try handle.write(contentsOf: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func stream(_ path: String, _ body: (Data) throws -> Void) throws {
        guard let entry = entries[path.precomposedStringWithCanonicalMapping] else {
            throw ImportError.missingFile(path)
        }
        do {
            _ = try archive.extract(entry, bufferSize: 64 * 1024, skipCRC32: false, consumer: body)
        } catch let error as ImportError {
            throw error
        } catch let error as CocoaError {
            throw error
        } catch {
            throw ImportError.unreadableArchive("\(path): \(error)")
        }
    }
}

/// The archive of an imported book, kept open so the app can take each resource out of it while it saves the book,
/// one at a time, instead of the importer holding every image in memory. Usable from one task at a time.
public final class BookArchive: @unchecked Sendable {
    let archive: EPUBArchive
    private let lock = NSLock()

    init(_ archive: EPUBArchive) { self.archive = archive }

    /// Writes the resource to `directory` in a file named by its hash, and checks the bytes against the hash the
    /// import recorded. A file that does not match is removed and reported. An existing file of that name is
    /// kept (resources are written once).
    @discardableResult
    public func write(_ resource: Resource, to directory: URL) throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        let destination = directory.appending(path: resource.hash)
        if FileManager.default.fileExists(atPath: destination.path) { return destination }
        let temporary = directory.appending(path: "\(resource.hash).partial")
        try? FileManager.default.removeItem(at: temporary)
        do {
            let actual = try archive.extract(resource.path, to: temporary)
            guard actual == resource.hash else { throw ImportError.resourceHashMismatch(resource.path) }
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        return destination
    }
}

func sha256Hex(_ data: Data) -> String { BookDocument.hash(data) }

/// SHA-256 of a file, read in pieces.
func sha256Hex(ofFileAt url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}
