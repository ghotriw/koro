import Foundation

/// Which engine speaks a voice: Phonon voice ids start with `phonon:`, every other id is Kokoro's.
public nonisolated enum SpeechEngineKind: String, CaseIterable, Identifiable, Sendable {
    case phonon, kokoro

    public var id: Self { self }
    public var title: String { self == .phonon ? "Phonon" : "Kokoro" }

    public static let phononVoicePrefix = "phonon:"

    public init(voiceID: String) {
        self = voiceID.hasPrefix(Self.phononVoicePrefix) ? .phonon : .kokoro
    }
}

public nonisolated enum SpeechPriority: Int, Comparable, Codable, Sendable {
    /// `request`: audio the user asked for on one entry. It goes before a book's batch and gives way to listening.
    case batch, request, listen

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Where the app's voice and speed are kept on this device, and what each engine starts with and remembers.
public nonisolated enum RememberedSpeech {
    public static let voiceKey = "lastSelectedVoice"
    public static let speedKey = "lastSelectedSpeed"

    /// The app's voice until the user chooses one. Phonon is faster than Kokoro and takes less memory.
    public static var initialVoice: String { defaultPhonon }

    static let defaultKokoro = "af_heart"
    static var defaultPhonon: String { SpeechEngineKind.phononVoicePrefix + "Teddy" }

    public static func key(for kind: SpeechEngineKind) -> String {
        kind == .phonon ? "lastPhononVoice" : "lastKokoroVoice"
    }

    public static func speedKey(for kind: SpeechEngineKind) -> String {
        kind == .phonon ? "lastPhononSpeed" : "lastKokoroSpeed"
    }

    public static let defaultSpeed = 1.0

    public static func defaultVoice(for kind: SpeechEngineKind) -> String {
        kind == .phonon ? defaultPhonon : defaultKokoro
    }
}
