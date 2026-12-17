import Foundation
import SwiftData

/// The only place that replaces or removes an entry's audio file, whatever the source: generation,
/// sync, a backup, alignment, import or a text edit.
///
/// The file name doesn't tell whether audio was replaced, as regeneration keeps it. So every change bumps
/// the entry's revision and is announced by `Change`.
final class AudioLibrary {
    /// Posted once the entry is in its final state, position included.
    struct Change: NotificationCenter.MainActorMessage {
        typealias Subject = AudioLibrary

        enum Kind { case installed, removed }

        let entryID: UUID
        let kind: Kind
    }

    /// Per entry id, for this run of the app.
    private static var revisions: [UUID: Int] = [:]

    static func revision(of entryID: UUID) -> Int { revisions[entryID, default: 0] }

    /// Work that reads the entry's current audio, such as hashing it, must no longer apply its result.
    static func supersede(_ entryID: UUID) { revisions[entryID, default: 0] += 1 }

    /// Moves `staged` to `destination` and makes it the entry's audio.
    ///
    /// Throws, leaving the entry as it was, when the file cannot be put in place.
    /// - Parameters:
    ///   - hash: the file's SHA-256. Known before the file is put in place: a peer that gets an entry whose
    ///     audio has no hash takes it without the audio, and never asks again.
    ///   - discard: takes the replaced file; callers that may still fail keep it until they have saved.
    ///   - update: the caller's other changes, including the position that suits this audio. Runs once the
    ///     file is in place.
    ///   - commit: saves the change, for callers that roll it back on failure. When it throws, nothing is
    ///     announced and the replaced file stays.
    static func install(
        _ staged: URL, as destination: URL, in entry: Entry, tokens: Data?, hash: String,
        discard: (URL) -> Void = { try? FileManager.default.removeItem(at: $0) },
        update: (Entry) -> Void, commit: () throws -> Void = {}
    ) throws {
        let fm = FileManager.default
        if staged != destination {
            if fm.fileExists(atPath: destination.path) {
                // Atomic: on failure the original stays in place.
                _ = try fm.replaceItemAt(destination, withItemAt: staged)
            } else {
                try fm.moveItem(at: staged, to: destination)
            }
        }
        let replaced = entry.audioFileURL

        update(entry)

        entry.audioFileURL = destination
        entry.tokens = tokens
        entry.audioHash = hash
        entry.fileSize = (try? fm.attributesOfItem(atPath: destination.path))?[.size] as? Int64

        try commit()
        if let replaced, replaced.lastPathComponent != destination.lastPathComponent {
            discard(file(of: replaced))
        }

        supersede(entry.id)
        NotificationCenter.default.post(Change(entryID: entry.id, kind: .installed))
    }

    /// Deletes the entry's audio. Its position was measured in that audio, so it goes too.
    static func removeAudio(from entry: Entry) {
        guard let url = entry.audioFileURL else { return }
        try? FileManager.default.removeItem(at: file(of: url))
        entry.audioFileURL = nil
        entry.audioHash = nil
        entry.fileSize = nil
        entry.lastPosition = nil
        supersede(entry.id)
        NotificationCenter.default.post(Change(entryID: entry.id, kind: .removed))
    }

    /// Where a saved audio URL points now: the container's path changes between launches.
    static func file(of url: URL) -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(url.lastPathComponent)
    }
}
