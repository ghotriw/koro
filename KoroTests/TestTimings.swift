import BookImport
import Foundation
import SwiftData

@testable import Koro
@testable import KoroLibrary

/// Installed audio always has word timings of its text (`AudioLibrary.install`), so the audio of a test does too.
extension Entry {
    /// Names the entry's audio and times every word of its text, each an equal share of `duration`.
    func timeAudio(duration: TimeInterval = 1, hash: String = UUID().uuidString) throws {
        recordBodyIdentity()
        audioHash = hash
        localAudioState = audioFileURL == nil ? .missing : .available
        setTimings(try evenTimings(duration: duration), for: projection)
    }

    func evenTimings(duration: TimeInterval = 1) throws -> Data {
        try Self.evenTimings(of: projection.text, duration: duration)
    }

    /// The same bytes every time, so that their hash can be compared.
    static func evenTimings(of text: String, duration: TimeInterval = 1) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(BookLibrary.evenWords(of: text, duration: duration))
    }

    /// Timings of `projection` and of the audio the entry has now.
    func setTimings(_ data: Data?, for projection: TextProjection) {
        setTimings(
            data, projectionVersion: TextProjection.version, textHash: projection.textHash, audioHash: audioHash)
    }
}

extension AudioLibrary {
    /// Installs audio with even timings of the entry's text.
    static func installTimed(
        _ staged: URL, as destination: URL, in entry: Entry, duration: TimeInterval = 1, hash: String,
        update: (Entry) -> Void = { _ in }, commit: () throws -> Void = {}
    ) throws {
        try install(
            staged, as: destination, in: entry, tokens: entry.evenTimings(duration: duration),
            timingsIdentity: entry.textIdentity, hash: hash, update: update, commit: commit)
    }

    // The calls below delete replaced files at once, which the app never does.

    static func install(
        _ staged: URL, as destination: URL, in entry: Entry, tokens: Data, timingsIdentity: TextIdentity,
        text: TimedText? = nil, hash: String, update: (Entry) -> Void, commit: () throws -> Void = {}
    ) throws {
        try install(
            staged, as: destination, in: entry, tokens: tokens, timingsIdentity: timingsIdentity, text: text,
            hash: hash, discard: { try? FileManager.default.removeItem(at: $0) }, update: update, commit: commit)
    }

    static func removeAudio(from entry: Entry) {
        removeAudio(from: entry, discard: { try? FileManager.default.removeItem(at: $0) })
    }

    /// As a change of its own, in the entry's library or, for an entry in none, in one made for it.
    static func changeText(of entry: Entry, to body: String, deletingRecording: Bool = false) throws {
        try LibraryTransaction.run(in: try library(of: entry), changingAudioOf: [entry.id]) {
            try changeText(of: entry, to: body, deletingRecording: deletingRecording, within: $0)
        }
    }

    static func freeNow(_ entry: Entry) throws {
        try LibraryTransaction.run(in: try library(of: entry), changingAudioOf: [entry.id]) {
            try free(entry, within: $0)
        }
    }

    private static func library(of entry: Entry) throws -> ModelContext {
        if let context = entry.modelContext { return context }
        let context = ModelContext(
            try ModelContainer(
                for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
        context.insert(entry)
        return context
    }
}

extension SyncEngine {
    /// Hands over a received file with its hash, as `FolderMerge` does.
    func receive(_ resource: Resource, at file: URL, from deviceID: UUID) throws {
        try receive(resource, at: file, hash: try FileHashing.sha256(url: file), from: deviceID)
    }
}

extension SyncEngine.Resource {
    /// Without what it belongs to.
    var kind: String { String(description.prefix { $0 != ":" }) }
}

/// A resource of an entry: its "body", "tokens" or "audio".
func resource(_ kind: String, of entry: UUID) -> SyncEngine.Resource {
    switch kind {
    case "body": .text(entry)
    case "tokens": .timings(entry)
    default: .audio(entry)
    }
}
