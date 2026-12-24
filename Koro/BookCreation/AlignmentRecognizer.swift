import AppleTranscription
import Foundation
import SpeechAlignmentRuntime

/// Hears the words of an audiobook on the device, so that alignment knows where to look for them.
enum AlignmentRecognizer {
    /// American and British models align both accents equally well: any that is on the device will do. The first time,
    /// if there is none, the system downloads one.
    static let english: SpeechRecognizer = { audio, progress in
        let american = Locale(identifier: "en-US")
        let locale = await AppleTranscriber.installedLocale(language: "en", preferred: american) ?? american
        if await AppleTranscriber.readiness(for: locale) == .needsModel {
            progress(.downloadingModel(0))
            try await AppleTranscriber.installModel(for: locale) { progress(.downloadingModel($0)) }
        }
        progress(.listening(0))
        return try await AppleTranscriber.transcribe(audio, locale: locale) { progress(.listening($0)) }
    }
}
