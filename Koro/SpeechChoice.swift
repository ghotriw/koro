import Foundation

/// Which engine speaks a voice: Phonon voice ids start with `phonon:`, every other id is Kokoro's.
nonisolated enum SpeechEngineKind: String, CaseIterable, Identifiable, Sendable {
    case phonon, kokoro

    var id: Self { self }
    var title: String { self == .phonon ? "Phonon" : "Kokoro" }

    static let phononVoicePrefix = "phonon:"

    init(voiceID: String) {
        self = voiceID.hasPrefix(Self.phononVoicePrefix) ? .phonon : .kokoro
    }
}

nonisolated enum SpeechPriority: Int, Comparable, Codable, Sendable {
    /// `request`: audio the user asked for on one entry. It goes before a book's batch and gives way to listening.
    case batch, request, listen

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Where the app's voice and speed are kept on this device, and what each engine starts with and remembers.
nonisolated enum RememberedSpeech {
    static let voiceKey = "lastSelectedVoice"
    static let speedKey = "lastSelectedSpeed"

    /// The app's voice until the user chooses one. Phonon is faster than Kokoro and takes less memory.
    static var initialVoice: String { defaultPhonon }

    static let defaultKokoro = "af_heart"
    static var defaultPhonon: String { SpeechEngineKind.phononVoicePrefix + "Teddy" }

    static func key(for kind: SpeechEngineKind) -> String {
        kind == .phonon ? "lastPhononVoice" : "lastKokoroVoice"
    }

    static func speedKey(for kind: SpeechEngineKind) -> String {
        kind == .phonon ? "lastPhononSpeed" : "lastKokoroSpeed"
    }

    static let defaultSpeed = 1.0

    static func defaultVoice(for kind: SpeechEngineKind) -> String {
        kind == .phonon ? defaultPhonon : defaultKokoro
    }
}
