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

        /// `freed`: the file was deleted on this device, the chapter's audio (hash, timings) stays.
        enum Kind { case installed, removed, freed }

        let entryID: UUID
        let kind: Kind
    }

    /// Posted while the old audio and its timings are still in place, so the player can save where it is.
    struct WillChange: NotificationCenter.MainActorMessage {
        typealias Subject = AudioLibrary

        let entryID: UUID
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
    ///   - timingsIdentity: the text identity the new `tokens` were made for; they are named for this audio
    ///     (`hash`). Without it the timings are installed as they are: kept with their own identities when
    ///     unchanged, of unknown ones when new. Timings kept while the audio changes stay named for the old audio,
    ///     so they are stale until timings for the new one arrive.
    ///   - discard: takes the replaced file; callers that may still fail keep it until they have saved.
    ///   - update: the caller's other changes, including the position that suits this audio. Runs once the
    ///     file is in place.
    ///   - commit: saves the change, for callers that roll it back on failure. When it throws, nothing is
    ///     announced and the replaced file stays.
    static func install(
        _ staged: URL, as destination: URL, in entry: Entry, tokens: Data?, timingsIdentity: TextIdentity? = nil,
        hash: String, discard: (URL) -> Void = { try? FileManager.default.removeItem(at: $0) },
        update: (Entry) -> Void, commit: () throws -> Void = {}
    ) throws {
        NotificationCenter.default.post(WillChange(entryID: entry.id))
        entry.keepPlaceAsText()
        let previousHash = entry.audioHash
        let previousTokens = entry.tokens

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
        // Say which audio the seconds were measured in before the entry takes another.
        entry.position.nameAudio(previousHash)

        update(entry)

        entry.audioFileURL = destination
        if let timingsIdentity {
            entry.setTimings(
                tokens, projectionVersion: timingsIdentity.version, textHash: timingsIdentity.hash, audioHash: hash)
        } else {
            entry.tokens = tokens
        }
        entry.audioHash = hash
        entry.localAudioState = .available
        entry.fileSize = (try? fm.attributesOfItem(atPath: destination.path))?[.size] as? Int64

        entry.position.settle(
            audioHash: hash, isBook: entry.folder?.kind == .book, words: { entry.words }, text: { entry.projection })
        // Seconds that came with the audio may be newer than the text position.
        if previousHash == hash {
            entry.keepPlaceAsText(previousTimings: previousTokens)
        } else {
            entry.keepPlaceAsText()
        }

        try commit()
        if let replaced, replaced.lastPathComponent != destination.lastPathComponent {
            discard(file(of: replaced))
        }

        supersede(entry.id)
        NotificationCenter.default.post(Change(entryID: entry.id, kind: .installed))
    }

    /// Deletes the entry's audio. The seconds were measured in it, so they go; the place in the text stays.
    static func removeAudio(from entry: Entry) {
        guard let url = entry.audioFileURL else { return }
        NotificationCenter.default.post(WillChange(entryID: entry.id))
        entry.keepPlaceAsText()
        try? FileManager.default.removeItem(at: file(of: url))
        entry.audioFileURL = nil
        entry.audioHash = nil
        entry.audioOrigin = nil
        entry.localAudioState = .none
        entry.fileSize = nil
        entry.position.clearSeconds()
        supersede(entry.id)
        NotificationCenter.default.post(Change(entryID: entry.id, kind: .removed))
    }

    enum FreeFailure: LocalizedError {
        case notGenerated, noFile

        var errorDescription: String? {
            switch self {
            case .notGenerated: "Audio from a file you chose may exist in one copy only, so it cannot be freed."
            case .noFile: "This chapter has no audio file on this device."
            }
        }
    }

    /// Frees the space of generated audio on this device (decision 20). The place is kept as text first, the file is
    /// deleted and the state becomes `evicted`. The hash, size, word timings and seconds stay: they belong to audio
    /// that still exists elsewhere, and apply again if the same file returns. The entry's version does not move, so
    /// no other device is told, and none loses its audio.
    static func free(_ entry: Entry) throws {
        guard entry.audioOrigin?.generated != nil else { throw FreeFailure.notGenerated }
        guard entry.audioHash != nil, let url = entry.audioFileURL else { throw FreeFailure.noFile }
        NotificationCenter.default.post(WillChange(entryID: entry.id))
        entry.keepPlaceAsText()
        try? FileManager.default.removeItem(at: file(of: url))
        entry.audioFileURL = nil
        entry.localAudioState = .evicted
        supersede(entry.id)
        NotificationCenter.default.post(Change(entryID: entry.id, kind: .freed))
    }

    /// The user asked for freed audio back: the next sync may fetch it.
    static func requestFetch(of entry: Entry) {
        if entry.localAudioState == .evicted { entry.localAudioState = .missing }
    }

    static func existingFile(for entry: Entry) -> URL? {
        guard let url = entry.audioFileURL.map(file(of:)), FileManager.default.fileExists(atPath: url.path)
        else { return nil }
        return url
    }

    /// Where a saved audio URL points now: the container's path changes between launches.
    static func file(of url: URL) -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(url.lastPathComponent)
    }
}
