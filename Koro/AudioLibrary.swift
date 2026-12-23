import BookImport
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

    static func announceWillChange(_ entryID: UUID) {
        NotificationCenter.default.post(WillChange(entryID: entryID))
    }

    static func announce(_ change: Change) {
        supersede(change.entryID)
        NotificationCenter.default.post(change)
    }

    /// The entries whose changed audio is being saved: `Change` follows at once if the save succeeds.
    private(set) static var entriesBeingStored: Set<UUID> = []

    /// Runs the save of changes to the audio of `entries`. It is announced as any other, before `Change`: who follows an
    /// entry's audio waits for that one, since until then the audio it holds is not what the entry describes.
    static func storing(_ entries: some Sequence<UUID>, _ save: () throws -> Void) rethrows {
        let outer = entriesBeingStored
        entriesBeingStored.formUnion(entries)
        defer { entriesBeingStored = outer }
        try save()
    }

    /// Announces the change now, or once `transaction` is stored.
    private static func announce(_ kind: Change.Kind, of entry: Entry, within transaction: LibraryTransaction?) {
        let change = Change(entryID: entry.id, kind: kind)
        if let transaction { transaction.announces(change) } else { announce(change) }
    }

    /// Moves `staged` to `destination` and makes it the entry's audio.
    ///
    /// Throws, leaving the entry as it was, when the file cannot be put in place. A file at `destination` is never
    /// replaced: the store may still name it if the change is not saved. So every new file gets a name of its own.
    /// - Parameters:
    ///   - transaction: the change this is a part of. It saves, removes the replaced file and tells the player;
    ///     `discard` and `commit` are not used.
    ///   - hash: the file's SHA-256. Known before the file is put in place: a peer that gets an entry whose
    ///     audio has no hash takes it without the audio, and never asks again.
    ///   - tokens: the word timings of this audio. Installed audio always has timings that fit the entry's text, so
    ///     that every place in the text has its second: without them it is refused before anything changes.
    ///   - timingsIdentity: the text identity `tokens` were made for.
    ///   - text: the entry's text once `update` has run, when `update` changes it.
    ///   - discard: takes the replaced file; callers that may still fail keep it until they have saved.
    ///   - update: the caller's other changes, including the position that suits this audio. Runs once the
    ///     file is in place.
    ///   - commit: saves the change, for callers that roll it back on failure. When it throws, nothing is
    ///     announced and the replaced file stays.
    static func install(
        _ staged: URL, as destination: URL, in entry: Entry, tokens: Data, timingsIdentity: TextIdentity,
        text: TimedText? = nil, hash: String, within transaction: LibraryTransaction? = nil,
        discard: (URL) -> Void = { try? FileManager.default.removeItem(at: $0) },
        update: (Entry) -> Void, commit: () throws -> Void = {}
    ) throws {
        if staged == destination { transaction?.adds(destination) }
        try requireUsable(tokens, identity: timingsIdentity, for: text ?? TimedText(entry.projection))
        if transaction == nil { announceWillChange(entry.id) }
        entry.keepPlaceAsText()
        let previousHash = entry.audioHash
        let previousTokens = entry.tokens

        let fm = FileManager.default
        if staged != destination {
            // Throws when there is a file already.
            try fm.moveItem(at: staged, to: destination)
            transaction?.adds(destination)
        }
        let replaced = entry.audioFileURL
        // Say which audio the seconds were measured in before the entry takes another.
        entry.position.nameAudio(previousHash)
        if let previousHash, previousHash != hash, entry.hasRecording { entry.deletedRecordings.append(previousHash) }

        update(entry)
        assert(entry.textIdentity == timingsIdentity, "The entry's text is not the one the timings were checked for")

        entry.audioFileURL = destination
        entry.setTimings(
            tokens, projectionVersion: timingsIdentity.version, textHash: timingsIdentity.hash, audioHash: hash)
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

        if transaction == nil { try storing([entry.id], commit) }
        if let replaced, replaced.lastPathComponent != destination.lastPathComponent {
            if let transaction { transaction.discards(file(of: replaced)) } else { discard(file(of: replaced)) }
        }
        announce(.installed, of: entry, within: transaction)
    }

    // MARK: - Timings

    /// A text that word timings are checked against.
    nonisolated struct TimedText: Equatable, Sendable {
        var identity: TextIdentity
        /// In UTF-16.
        var length: Int

        init(identity: TextIdentity, length: Int) {
            self.identity = identity
            self.length = length
        }

        init(_ projection: TextProjection) {
            self.init(identity: projection.identity, length: projection.text.utf16.count)
        }
    }

    nonisolated enum UnusableTimings: LocalizedError {
        case otherText, noWords

        var errorDescription: String? {
            switch self {
            case .otherText: "The audio was made for another text, so it was not added."
            case .noWords: "The audio has no word timings that fit the text, so it was not added."
            }
        }
    }

    /// Throws unless `tokens` were made for `text` and place at least one word in it.
    nonisolated static func requireUsable(_ tokens: Data?, identity: TextIdentity?, for text: TimedText) throws {
        guard identity == text.identity else { throw UnusableTimings.otherText }
        guard let tokens, let words = try? JSONDecoder().decode([WordToken].self, from: tokens), !words.isEmpty,
            words.allSatisfy({
                $0.nsRange.fits(in: text.length) && $0.startTime.isFinite && $0.endTime.isFinite && $0.startTime >= 0
                    && $0.endTime >= $0.startTime
            })
        else { throw UnusableTimings.noWords }
    }

    // MARK: - Editing the text

    struct RecordingWouldBeLost: LocalizedError {
        var errorDescription: String? { "Nothing in the new text matches the recording." }
    }

    /// Changes the entry's text together with its audio, whether or not the file is on this device. Generated audio
    /// speaks the old text and can be made again, so it goes. A recording stays, with the timings of the words that
    /// are still there.
    /// - Parameter deletingRecording: the user agreed to delete a recording none of whose words are left; without it
    ///   such an edit throws and changes nothing.
    /// `transaction` and `discard` are as in `install`.
    static func changeText(
        of entry: Entry, to body: String, deletingRecording: Bool = false,
        within transaction: LibraryTransaction? = nil,
        discard: (URL) -> Void = { try? FileManager.default.removeItem(at: $0) }
    ) throws {
        let text = MarkdownProjection.make(body: body)
        if let hash = entry.audioHash, entry.textIdentity != text.identity {
            if !entry.hasRecording {
                removeAudio(from: entry, within: transaction, discard: discard)
            } else if let tokens = entry.timings(carriedTo: text) {
                entry.keepPlaceAsText()
                entry.setTimings(
                    tokens, projectionVersion: text.identity.version, textHash: text.identity.hash, audioHash: hash)
            } else if deletingRecording {
                removeAudio(from: entry, within: transaction, discard: discard)
                entry.deletedRecordings.append(hash)
            } else {
                throw RecordingWouldBeLost()
            }
        }
        entry.replaceBody(body)
    }

    // MARK: - Recordings

    /// What becomes of the entry's audio when another copy of the entry, from a peer or a backup, is taken.
    enum RecordingFate {
        /// The other copy's audio, or its lack of any, applies.
        case givesWay
        /// The recording stays, with these timings of the other copy's text.
        case stays(timings: Data)
        /// The recording cannot stay with the other copy's text or audio: the entry is left as it is.
        case blocks
    }

    /// A recording may exist in one copy, and the other device may never have known it. It gives way only when the user
    /// deleted or replaced it there. Otherwise speech, which can be made again, gives way to it; another recording does
    /// not.
    /// - Parameters:
    ///   - text: the text the entry would get. Projected only for a recording whose timings have to move to it: a sync
    ///     asks this for every entry it updates.
    ///   - audioHash: the audio of the other copy, nil for none.
    ///   - audioIsRecording: that audio is here to be installed and is a recording too.
    ///   - deleted: the other copy's `deletedRecordings`.
    static func fateOfRecording(
        of entry: Entry, text: @autoclosure () -> TextProjection, audioHash: String?, audioIsRecording: Bool,
        deleted: [String]
    ) -> RecordingFate {
        guard entry.hasRecording, let hash = entry.audioHash, hash != audioHash else { return .givesWay }
        func count(_ list: [String]) -> Int { list.count { $0 == hash } }
        if count(deleted) > count(entry.deletedRecordings) { return .givesWay }
        guard !audioIsRecording, let timings = entry.timings(carriedTo: text()) else { return .blocks }
        return .stays(timings: timings)
    }

    // MARK: - Removing

    /// Deletes the entry's audio, or its record when the file is on another device. The seconds were measured in it,
    /// so they go with the timings; the place in the text stays.
    /// `transaction` and `discard` are as in `install`.
    static func removeAudio(
        from entry: Entry, within transaction: LibraryTransaction? = nil,
        discard: (URL) -> Void = { try? FileManager.default.removeItem(at: $0) }
    ) {
        guard entry.audioFileURL != nil || entry.audioHash != nil else { return }
        if transaction == nil { announceWillChange(entry.id) }
        entry.keepPlaceAsText()
        if let url = entry.audioFileURL {
            if let transaction { transaction.discards(file(of: url)) } else { discard(file(of: url)) }
        }
        entry.audioFileURL = nil
        entry.audioHash = nil
        entry.audioOrigin = nil
        entry.localAudioState = .none
        entry.fileSize = nil
        entry.tokens = nil
        entry.position.clearSeconds()
        announce(.removed, of: entry, within: transaction)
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
        announceWillChange(entry.id)
        entry.keepPlaceAsText()
        try? FileManager.default.removeItem(at: file(of: url))
        entry.audioFileURL = nil
        entry.localAudioState = .evicted
        announce(.freed, of: entry, within: nil)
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
