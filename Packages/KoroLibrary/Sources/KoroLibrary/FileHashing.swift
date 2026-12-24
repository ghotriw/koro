import CryptoKit
import Foundation

public enum FileHashing {
    /// SHA-256 of no bytes: the `tokensHash` of an entry without word timings.
    public nonisolated static let emptyHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    /// SHA-256 of a file, streamed in 1 MB chunks. Safe for large files. Nonisolated — pure I/O.
    /// SHA-256 of a UTF-8 string. Cheap; safe on main actor for typical body sizes.
    public nonisolated static func sha256(string: String) -> String {
        sha256(data: Data(string.utf8))
    }

    public nonisolated static func sha256(data: Data) -> String {
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The hash of the whole file. Throws when the file cannot be opened or read to its end.
    public nonisolated static func sha256(url: URL) throws -> String {
        let bufferSize = 1024 * 1024
        let stream = InputStream(url: url)!
        stream.open()
        defer { stream.close() }

        var hasher = SHA256()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }

        while stream.hasBytesAvailable {
            let bytesRead = stream.read(buffer, maxLength: bufferSize)
            guard bytesRead > 0 else { break }
            hasher.update(data: Data(bytes: buffer, count: bytesRead))
        }
        // A failed open or read ends the loop too: what was read so far is not the file.
        if stream.streamStatus == .error { throw stream.streamError ?? CocoaError(.fileReadUnknown) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
