import CryptoKit
import Foundation

enum FileHashing {
    /// SHA-256 of no bytes: the `tokensHash` of an entry without word timings.
    nonisolated static let emptyHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    /// SHA-256 of a file, streamed in 1 MB chunks. Safe for large files. Nonisolated — pure I/O.
    /// SHA-256 of a UTF-8 string. Cheap; safe on main actor for typical body sizes.
    nonisolated static func sha256(string: String) -> String {
        sha256(data: Data(string.utf8))
    }

    nonisolated static func sha256(data: Data) -> String {
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The hash of the whole file. Throws when the file cannot be opened or read to its end.
    nonisolated static func sha256(url: URL) throws -> String {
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

    /// Fills in missing `audioHash`/`fileSize` on entries and `coverHash` on folders.
    /// Snapshots Sendable values on the main actor, then hashes in a background task.
    @MainActor
    static func backfillHashes(entries: [Entry], folders: [Folder]) {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let coversDir = docs.appendingPathComponent("Covers")

        // Snapshot only the Sendable data we need; keep ObjectIdentifier to match back
        struct EntrySnapshot {
            let objectID: ObjectIdentifier
            let resolvedURL: URL
            let entryID: UUID
            let revision: Int
        }
        struct FolderSnapshot {
            let objectID: ObjectIdentifier
            let coverURL: URL
        }

        // Body hash is cheap — fill in synchronously here on main actor
        for e in entries where e.bodyHash == nil || e.renderedTextHash == nil || e.projectionVersion == nil {
            if e.contentKind == .markdown { e.recordBodyIdentity() }
        }

        let entrySnapshots: [EntrySnapshot] = entries.compactMap { e in
            guard e.audioHash == nil, let url = e.audioFileURL else { return nil }
            let resolved = docs.appendingPathComponent(url.lastPathComponent)
            guard fm.fileExists(atPath: resolved.path) else { return nil }
            return EntrySnapshot(
                objectID: ObjectIdentifier(e), resolvedURL: resolved, entryID: e.id,
                revision: AudioLibrary.revision(of: e.id))
        }

        let folderSnapshots: [FolderSnapshot] = folders.compactMap { f in
            guard f.coverHash == nil, let name = f.coverImageName else { return nil }
            let coverURL = coversDir.appendingPathComponent(name)
            guard fm.fileExists(atPath: coverURL.path) else { return nil }
            return FolderSnapshot(objectID: ObjectIdentifier(f), coverURL: coverURL)
        }

        // Build lookup maps before leaving main actor
        let entryByID = Dictionary(uniqueKeysWithValues: entries.map { (ObjectIdentifier($0), $0) })
        let folderByID = Dictionary(uniqueKeysWithValues: folders.map { (ObjectIdentifier($0), $0) })

        Task { @MainActor in
            let (finalEntryResults, finalFolderResults) = await Task.detached(priority: .background) {
                var entryResults: [(EntrySnapshot, String, Int64)] = []
                for snap in entrySnapshots {
                    guard let hash = try? FileHashing.sha256(url: snap.resolvedURL) else { continue }
                    let size =
                        (try? FileManager.default.attributesOfItem(atPath: snap.resolvedURL.path)[.size] as? Int64) ?? 0
                    entryResults.append((snap, hash, size))
                }

                var folderResults: [(ObjectIdentifier, String)] = []
                for snap in folderSnapshots {
                    guard let hash = try? FileHashing.sha256(url: snap.coverURL) else { continue }
                    folderResults.append((snap.objectID, hash))
                }
                return (entryResults, folderResults)
            }.value

            for (snap, hash, size) in finalEntryResults {
                // The audio may have been replaced, or the entry deleted, while hashing.
                guard AudioLibrary.revision(of: snap.entryID) == snap.revision, let entry = entryByID[snap.objectID]
                else { continue }
                entry.audioHash = hash
                entry.fileSize = size
                entry.localAudioState = .available
                // Timings written while this audio was not hashed yet were made for it: the revision check above
                // says it has not changed since.
                if entry.tokensAudioHash == Entry.pendingTimingsAudio { entry.tokensAudioHash = hash }
            }
            for (oid, hash) in finalFolderResults {
                folderByID[oid]?.coverHash = hash
            }
        }
    }
}
