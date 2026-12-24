import BookImport
import Foundation
import SwiftData

/// Audio made for an entry and not yet installed: the encoded file, its word timings and what it was made from.
/// Lives in its own scratch folder until `install` moves it out or `discard` removes it.
nonisolated struct StagedSpeech: Sendable {
    let entryID: UUID
    let directory: URL
    let audioURL: URL
    let tokens: Data
    let audioHash: String
    /// The identity of the text the audio was made from, read when generation started.
    let textIdentity: TextIdentity
    let voice: String
    let speed: Double
    let modelVersion: String

    var origin: AudioOrigin {
        SpeechInput.origin(textIdentity: textIdentity, voice: voice, speed: speed, modelVersion: modelVersion)
    }

    func discard() { try? FileManager.default.removeItem(at: directory) }

    /// Makes this the audio of `entry`, as a part of `transaction`.
    @MainActor
    func install(in entry: Entry, within transaction: LibraryTransaction) throws {
        // Another name every time, so that new audio never lands on the current file.
        let file = LibraryFiles.app.audio.appending(
            path: "tts-\(entry.id.uuidString)-\(UUID().uuidString).m4a")
        try AudioLibrary.install(
            audioURL, as: file, in: entry, tokens: tokens, timingsIdentity: textIdentity, hash: audioHash,
            within: transaction
        ) { entry in
            entry.audioOrigin = origin
            entry.recordBodyIdentity()
            entry.markAsUpdated()
        }
        transaction.afterStoring(discard)
    }

    /// Makes this the audio of `entry`, which is in the library, stored whole or not at all. When this throws, the caller
    /// discards it.
    @MainActor
    func install(in entry: Entry, save: (ModelContext) throws -> Void = { try $0.save() }) throws {
        guard let context = entry.modelContext else { throw EntryChanged() }
        try LibraryTransaction.run(in: context, changingAudioOf: [entry.id], save: save) {
            try install(in: entry, within: $0)
        }
    }

    struct EntryChanged: LocalizedError {
        var errorDescription: String? { "The entry changed while its audio was being made. Generate it again." }
    }

    /// The text or the audio can change while speech is made: an edit, a sync. So can the entry be deleted, and its
    /// properties must not be read then.
    /// - Parameter audio: the entry's audio when the speech was asked for.
    @MainActor
    func requireUnchanged(_ entry: Entry, audio: AlignmentBookCreationService.CurrentAudio?) throws {
        guard entry.modelContext != nil, !entry.isDeleted, entry.textIdentity == textIdentity,
            AlignmentBookCreationService.CurrentAudio(of: entry) == audio
        else { throw EntryChanged() }
    }
}
