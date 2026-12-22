import CryptoKit
import Foundation
import KoroModels
import SwiftData

// Phase 4a, step 1 (docs/books-speech.md, decisions 9 to 13 and 19): what a book speaks with, what each chapter's
// audio was made with, where the chapter's audio comes from, whether this device has the file, and the file the
// user chose for a chapter.

// MARK: - The book's speech settings

/// The voice and speed a book is spoken with, with one date for the pair. The engine follows from the voice. A book
/// takes the last chosen voice and speed at import and keeps them; changing them marks generated audio outdated
/// and queues nothing by itself.
nonisolated struct BookSpeechSettings: Codable, Equatable, Sendable {
    var voice: String
    var speed: Double
    var updatedAt: Date

    var engine: SpeechEngineKind { SpeechEngineKind(voiceID: voice) }

    /// The app's voice and speed: the user's last choice on this device, or the built-in one before any choice.
    /// Entries outside books are spoken with it, and new books and generation start from it.
    static func lastSelected(defaults: UserDefaults = .standard, now: Date = .now) -> BookSpeechSettings {
        BookSpeechSettings(
            voice: defaults.string(forKey: RememberedSpeech.voiceKey) ?? RememberedSpeech.initialVoice,
            speed: defaults.object(forKey: RememberedSpeech.speedKey) as? Double ?? RememberedSpeech.defaultSpeed,
            updatedAt: now)
    }

    /// Makes the user's choice the app's voice and speed, and the engine's remembered ones.
    static func select(voice: String, speed: Double, defaults: UserDefaults = .standard) {
        let engine = SpeechEngineKind(voiceID: voice)
        defaults.set(voice, forKey: RememberedSpeech.key(for: engine))
        defaults.set(speed, forKey: RememberedSpeech.speedKey(for: engine))
        defaults.set(voice, forKey: RememberedSpeech.voiceKey)
        defaults.set(speed, forKey: RememberedSpeech.speedKey)
    }

    /// Whether `other` replaces this value: it is dated later, or dated equally and ordered after it, so two
    /// devices that chose at the same instant still end with one value.
    func isReplaced(by other: BookSpeechSettings) -> Bool {
        if other.updatedAt != updatedAt { return other.updatedAt > updatedAt }
        return (other.voice, other.speed) > (voice, speed)
    }
}

extension Folder {
    /// The book's voice and speed, whole. Nil for a folder that has none, which is every collection. Set only
    /// through `setSpeechSettings` and `mergeSpeechSettings`, so its parts never come apart.
    var speechSettings: BookSpeechSettings? {
        guard let speechVoice, let speechSpeed, let speechUpdatedAt else { return nil }
        return BookSpeechSettings(voice: speechVoice, speed: speechSpeed, updatedAt: speechUpdatedAt)
    }

    private func store(_ settings: BookSpeechSettings?) {
        if speechVoice != settings?.voice { speechVoice = settings?.voice }
        if speechSpeed != settings?.speed { speechSpeed = settings?.speed }
        if speechUpdatedAt != settings?.updatedAt { speechUpdatedAt = settings?.updatedAt }
    }

    /// The user's choice, or the import's. Dated after the stored date even when this clock is behind the device
    /// that set it. The same choice again changes nothing.
    func setSpeechSettings(voice: String, speed: Double, now: Date = .now) {
        if let stored = speechSettings, stored.voice == voice, stored.speed == speed { return }
        store(
            BookSpeechSettings(
                voice: voice, speed: speed, updatedAt: dateOfChange(now, after: speechUpdatedAt)))
    }

    /// Takes another copy's settings whole when they are newer. Returns whether it did.
    @discardableResult
    func mergeSpeechSettings(_ other: BookSpeechSettings?) -> Bool {
        guard let other else { return false }
        if let stored = speechSettings, !stored.isReplaced(by: other) { return false }
        store(other)
        return true
    }
}

extension Entry {
    /// What the entry is spoken with on the fly when its file is not here: the book's settings in a book, the app's
    /// elsewhere. Nil when it is not spoken: its source is the user's file, or it is an entry outside books whose
    /// audio exists but is not on this device.
    func liveSpeechSettings(defaults: UserDefaults = .standard) -> BookSpeechSettings? {
        guard audioSource == .book else { return nil }
        if let folder, folder.kind == .book { return folder.speechSettings }
        guard audioFileURL == nil, audioHash == nil else { return nil }
        return .lastSelected(defaults: defaults, now: .distantPast)
    }
}

// MARK: - What the audio was made with

/// What a chapter's current audio was made with. Stored with the audio, because `speechInputHash` cannot be read
/// back into its parts, and set in the same save as the audio: there is no origin without audio and no audio
/// without one. Synced and backed up with `audioHash`.
nonisolated enum AudioOrigin: Codable, Equatable, Sendable {
    /// Made by an engine from the chapter's text.
    case generated(Generated)
    /// A file the user chose or imported. `name` is for display.
    case userFile(name: String)

    nonisolated struct Generated: Codable, Equatable, Sendable {
        var voice: String
        var speed: Double
        /// The engine's model version: the revision of its model pack.
        var modelVersion: String
        /// What the audio was made for; see `SpeechInput`.
        var speechInputHash: String

        var engine: SpeechEngineKind { SpeechEngineKind(voiceID: voice) }
    }

    var isUserFile: Bool {
        if case .userFile = self { return true }
        return false
    }

    var generated: Generated? {
        if case .generated(let generated) = self { return generated }
        return nil
    }

    /// For the backup, which holds JSON objects.
    var jsonObject: Any? {
        (try? JSONEncoder().encode(self)).flatMap { try? JSONSerialization.jsonObject(with: $0) }
    }

    init?(jsonObject: Any?) {
        guard let jsonObject, JSONSerialization.isValidJSONObject(jsonObject),
            let data = try? JSONSerialization.data(withJSONObject: jsonObject),
            let origin = try? JSONDecoder().decode(AudioOrigin.self, from: data)
        else { return nil }
        self = origin
    }
}

/// Everything that decides whether generated audio is current, hashed in one place. The text enters by its
/// identity (`renderedTextHash` with the projection version), so a change of Markdown formatting alone does not
/// outdate audio.
nonisolated enum SpeechInput {
    /// Speeds go in steps of 0.05, and the generator takes a `Float`, which cannot hold 1.1 exactly. The speed is
    /// rounded to its step wherever it is hashed or stored, so the same choice always gives the same value.
    static func normalized(speed: Double) -> Double { (speed * 20).rounded() / 20 }

    static func hash(textIdentity: TextIdentity, voice: String, speed: Double, modelVersion: String) -> String {
        var hasher = SHA256()
        // A separator no field contains keeps neighbouring fields apart.
        for field in [
            String(textIdentity.version), textIdentity.hash, voice, String(normalized(speed: speed).bitPattern),
            modelVersion,
        ] {
            hasher.update(data: Data(field.utf8))
            hasher.update(data: Data([0]))
        }
        // A table, not `String(format:)` per byte: the audio screen hashes every chapter of a book.
        let digits = Array("0123456789abcdef".utf8)
        var hex: [UInt8] = []
        hex.reserveCapacity(SHA256.byteCount * 2)
        for byte in hasher.finalize() {
            hex.append(digits[Int(byte >> 4)])
            hex.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: hex, as: UTF8.self)
    }

    /// The origin of audio generated now for a text with `identity`.
    static func origin(
        textIdentity: TextIdentity, voice: String, speed: Double, modelVersion: String
    ) -> AudioOrigin {
        .generated(
            AudioOrigin.Generated(
                voice: voice, speed: normalized(speed: speed), modelVersion: modelVersion,
                speechInputHash: hash(
                    textIdentity: textIdentity, voice: voice, speed: speed, modelVersion: modelVersion)))
    }
}

extension SpeechEngineKind {
    /// The version of the engine's model: the revision its pack is pinned to. Empty for an engine whose pack the
    /// build does not list, so no audio of it is ever taken for current by accident.
    @MainActor var modelVersion: String { ModelStore.shared.pack(rawValue)?.revision ?? "" }
}

extension Entry {
    /// Generated audio whose input differs from what the book's settings and the chapter's text give now. It
    /// stays and plays until the user generates it again. Audio from a user file is never outdated by the
    /// settings, and neither is a chapter without audio or a book without settings.
    /// - Parameter modelVersion: the model version of an engine; `SpeechEngineKind.modelVersion` in the app.
    func hasOutdatedAudio(
        settings: BookSpeechSettings?, modelVersion: (SpeechEngineKind) -> String
    ) -> Bool {
        guard audioHash != nil, let generated = audioOrigin?.generated, let settings else { return false }
        let current = SpeechInput.hash(
            textIdentity: textIdentity, voice: settings.voice, speed: settings.speed,
            modelVersion: modelVersion(settings.engine))
        return current != generated.speechInputHash
    }

    var audioOrigin: AudioOrigin? {
        get { audioOriginData.flatMap { try? JSONDecoder().decode(AudioOrigin.self, from: $0) } }
        set {
            let data = newValue.flatMap { try? JSONEncoder().encode($0) }
            if data != audioOriginData { audioOriginData = data }
        }
    }

    /// Brings `localAudioState` in line with what is here after a sync or a restore set `audioHash` without
    /// installing a file: no audio, the file is here, or it is missing. Freed audio stays freed.
    @MainActor func reconcileLocalAudioState() {
        guard audioHash != nil else {
            localAudioState = .none
            return
        }
        if localAudioState == .evicted { return }
        let here = audioFileURL.map { FileManager.default.fileExists(atPath: AudioLibrary.file(of: $0).path) } ?? false
        localAudioState = here ? .available : .missing
    }

    /// The entry's audio came from the user's file and may exist in one copy, here or on another device: a text edit
    /// does not drop it, and freeing it is refused.
    var hasRecording: Bool { audioHash != nil && audioOrigin?.generated == nil }

    /// Takes the deletions another copy knows of; a recording deleted several times counts as often as either copy says.
    func mergeDeletedRecordings(_ other: [String]) {
        var missing = other
        for hash in deletedRecordings {
            if let index = missing.firstIndex(of: hash) { missing.remove(at: index) }
        }
        if !missing.isEmpty { deletedRecordings += missing }
    }

    /// The user's choice of source. Dated after the stored date even when this clock is behind the device that
    /// set it. The same source again changes nothing.
    func setAudioSource(_ source: AudioSource, now: Date = .now) {
        guard source != audioSource else { return }
        mergeAudioSource(source, updatedAt: dateOfChange(now, after: audioSourceUpdatedAt))
    }

    /// Takes another copy's source if it was set later. A copy without a date never set it.
    func mergeAudioSource(_ source: AudioSource, updatedAt date: Date?) {
        guard let date, date > (audioSourceUpdatedAt ?? .distantPast) else { return }
        audioSource = source
        audioSourceUpdatedAt = date
    }
}

// MARK: - Source and local state

/// Where a chapter's audio is meant to come from. Separate from the audio it has and from the file chosen for it
/// (decision 12): a chapter whose source is a user file is never queued for generation, on any device.
nonisolated enum AudioSource: String, Codable, Equatable, Sendable {
    /// The book's speech settings.
    case book
    /// A file the user chose for the chapter.
    case userFile
}

/// Whether this device has the file of the chapter's `audioHash`. Local; never sent. A chapter without audio
/// (`audioHash` is nil) is `none`.
nonisolated enum LocalAudioState: String, Codable, Equatable, Sendable {
    case none
    /// The file of `audioHash` is here.
    case available
    /// `audioHash` is set and its file is not here: not yet received, lost or restored without it. Fetched.
    case missing
    /// The user freed the space. Fetched only when the user asks.
    case evicted
}

// MARK: - The file chosen for a chapter

/// A file the user chose to align a chapter with, kept apart from any job: files can be chosen for ten chapters
/// today and aligned tomorrow. Local; never synced or backed up. The copy lives in
/// `Application Support/AudioJobs/<file id>.<extension>`, with a new file id for every choice, so choosing another
/// file never touches the copy a running job reads.
@Model
nonisolated final class ChosenAudioFile {
    /// One per chapter.
    @Attribute(.unique) var entryID: UUID
    var fileID: UUID
    /// The file's name as the user knows it, for display.
    var originalName: String
    var fileExtension: String
    var chosenAt: Date

    init(entryID: UUID, fileID: UUID = UUID(), originalName: String, fileExtension: String, chosenAt: Date = .now) {
        self.entryID = entryID
        self.fileID = fileID
        self.originalName = originalName
        self.fileExtension = fileExtension
        self.chosenAt = chosenAt
    }

    /// Where the copy lives, below `directory`.
    func copyURL(in directory: URL = ChosenAudioFile.directory) -> URL {
        directory.appending(path: "\(fileID.uuidString).\(fileExtension)")
    }

    static var directory: URL {
        URL.applicationSupportDirectory.appending(path: "AudioJobs", directoryHint: .isDirectory)
    }
}
