import Foundation
import KoroModels
import SpeechAlignmentCore
import SwiftData

// What the linked sources name from files that need the speech engines or the app's views. The scenarios make no speech,
// align nothing and delete nothing, so only what the models read is real here.

extension WordToken {
    nonisolated static func remapped(_ data: Data?, from old: String, to new: String) -> Data {
        fatalError("not used by the bench")
    }
}

nonisolated extension NSRange {
    func fits(in count: Int) -> Bool {
        location >= 0 && location <= count && length > 0 && length <= count - location
    }
}

nonisolated enum SpeechPriority: Int, Comparable, Codable, Sendable {
    case batch, request, listen

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

nonisolated enum SpeechEngineKind: String, CaseIterable, Sendable {
    case phonon, kokoro

    init(voiceID: String) {
        self = voiceID.hasPrefix("phonon") ? .phonon : .kokoro
    }
}

nonisolated enum RememberedSpeech {
    static let voiceKey = "lastSelectedVoice"
    static let speedKey = "lastSelectedSpeed"
    static let initialVoice = "af_heart"
    static let defaultSpeed = 1.0

    static func key(for kind: SpeechEngineKind) -> String { "voice.\(kind.rawValue)" }
    static func speedKey(for kind: SpeechEngineKind) -> String { "speed.\(kind.rawValue)" }
}

enum AlignmentBookCreationService {
    nonisolated struct CurrentAudio: Equatable, Sendable {
        var hash: String?
        var file: String?

        init?(of entry: Entry) {
            guard entry.audioFileURL != nil || entry.audioHash != nil else { return nil }
            hash = entry.audioHash
            file = entry.audioFileURL?.lastPathComponent
        }
    }
}

enum AudioQueue {
    static func forget(entryID: UUID, in context: ModelContext) { fatalError("not used by the bench") }
    static func forgetRecords(entryID: UUID, in context: ModelContext) -> () -> Void {
        fatalError("not used by the bench")
    }
}

/// No model packs: the bench compares no audio with the settings.
extension ModelStore {
    static var shared: ModelStore { fatalError("not used by the bench") }
}
