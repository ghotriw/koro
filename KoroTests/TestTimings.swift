import BookImport
import Foundation

@testable import Koro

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
}
