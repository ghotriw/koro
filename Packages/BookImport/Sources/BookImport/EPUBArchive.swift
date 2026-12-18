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
