import AVFoundation
import ForcedAlignment
import Foundation
import Speech

/// Hears the words of a recording with Apple's `SpeechTranscriber`, on the device: the sound goes nowhere, and no
/// permission is needed. The system downloads the model of a language, keeps it and shares it between apps.
@available(iOS 26, macOS 26, *)
public struct AppleRecognizer: SpeechRecognizer {
    /// The model wanted. Any other of the same language that is on the device will do: American and British models
    /// align both accents equally well.
    public var locale: Locale
    /// Whether `recognize` downloads a model when the device has none of the language. Without one it throws
    /// `Failure.modelMissing`, and the alignment goes by the sound alone.
    public var downloadsModel: Bool

    public init(locale: Locale = Locale(identifier: "en-US"), downloadsModel: Bool = true) {
        self.locale = locale
        self.downloadsModel = downloadsModel
    }

    public enum Readiness: Equatable, Sendable {
        /// This device or this language is not supported.
        case unsupported
        /// `installModel` has to download the model first.
        case needsModel
        case ready
    }

    public enum Failure: LocalizedError, Equatable {
        case unsupported
        case modelMissing

        public var errorDescription: String? {
            switch self {
            case .unsupported: "Speech recognition does not support this device or language."
            case .modelMissing: "The speech recognition model of this language is not installed."
            }
        }
    }

    public func readiness() async -> Readiness { await Self.readiness(for: usableLocale()) }

    /// Downloads the model ahead of time. Returns at once when it is there. `progress` goes from 0 to 1. The system may
    /// wait for a better network for as long as it takes: the caller decides how long to wait.
    public func installModel(progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        try await Self.installModel(for: usableLocale(), progress: progress)
    }

    public func recognize(
        _ audio: URL, progress: @escaping @Sendable (RecognitionProgress) -> Void
    ) async throws -> [HeardWord] {
        let locale = await usableLocale()
        if downloadsModel, await Self.readiness(for: locale) == .needsModel {
            progress(.downloadingModel(0))
            try await Self.installModel(for: locale) { progress(.downloadingModel($0)) }
        }
        progress(.listening(0))
        return try await Self.transcribe(audio, locale: locale) { progress(.listening($0)) }
    }

    private func usableLocale() async -> Locale {
        guard let language = locale.language.languageCode?.identifier else { return locale }
        return await Self.installedLocale(language: language, preferred: locale) ?? locale
    }

    static func readiness(for locale: Locale) async -> Readiness {
        guard let locale = await supported(locale) else { return .unsupported }
        switch await AssetInventory.status(forModules: [transcriber(for: locale)]) {
        case .installed: return .ready
        case .supported, .downloading:
            // Also the answer for a model that is on the device, but that this app has not reserved yet.
            let installed = await SpeechTranscriber.installedLocales.map { $0.identifier(.bcp47) }
            return installed.contains(locale.identifier(.bcp47)) ? .ready : .needsModel
        case .unsupported: return .unsupported
        @unknown default: return .unsupported
        }
    }

    /// A locale of the language, such as "en", whose model is on the device: `preferred` if it is, or else any.
    static func installedLocale(language: String, preferred: Locale) async -> Locale? {
        guard SpeechTranscriber.isAvailable else { return nil }
        let installed = await SpeechTranscriber.installedLocales.filter {
            $0.language.languageCode?.identifier == language
        }
        return installed.first { $0.identifier(.bcp47) == preferred.identifier(.bcp47) } ?? installed.first
    }

    static func installModel(
        for locale: Locale, progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        guard let locale = await supported(locale) else { throw Failure.unsupported }
        try await reserve(locale)
        guard
            let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber(for: locale)])
        else { return }
        let observation = request.progress.observe(\.fractionCompleted, options: [.initial, .new]) { value, _ in
            progress(value.fractionCompleted)
        }
        defer { observation.invalidate() }
        try await request.downloadAndInstall()
    }

    /// Never downloads: throws `modelMissing` when the model is not installed. `progress` is the share of the recording
    /// heard. Cancel the task to stop.
    static func transcribe(
        _ audio: URL, locale: Locale, progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> [HeardWord] {
        try Task.checkCancellation()
        switch await readiness(for: locale) {
        case .unsupported: throw Failure.unsupported
        case .needsModel: throw Failure.modelMissing
        case .ready: break
        }
        guard let locale = await supported(locale) else { throw Failure.unsupported }
        try await reserve(locale)
        let transcriber = transcriber(for: locale)
        let file = try AVAudioFile(forReading: audio)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        return try await withTaskCancellationHandler {
            async let heard = words(from: transcriber, duration: duration, progress: progress)
            do {
                if let last = try await analyzer.analyzeSequence(from: file) {
                    try await analyzer.finalizeAndFinish(through: last)
                } else {
                    await analyzer.cancelAndFinishNow()
                }
            } catch {
                // The results end only with the analysis.
                await analyzer.cancelAndFinishNow()
                try Task.checkCancellation()
                throw error
            }
            let result = try await heard
            try Task.checkCancellation()
            return result
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    private static func words(
        from transcriber: SpeechTranscriber, duration: Double, progress: @Sendable (Double) -> Void
    ) async throws -> [HeardWord] {
        var words: [HeardWord] = []
        for try await result in transcriber.results {
            for run in result.text.runs {
                guard let time = run.audioTimeRange else { continue }
                words.append(
                    HeardWord(
                        text: String(result.text[run.range].characters), start: time.start.seconds,
                        end: time.end.seconds))
            }
            if let end = words.last?.end, duration > 0 { progress(min(1, end / duration)) }
        }
        return words
    }

    private static func supported(_ locale: Locale) async -> Locale? {
        guard SpeechTranscriber.isAvailable else { return nil }
        return await SpeechTranscriber.supportedLocale(equivalentTo: locale)
    }

    private static func transcriber(for locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
    }

    /// An app uses a model only while it has reserved it, and may reserve a few. Another gives way; the system
    /// removes its model later if no other app needs it.
    private static func reserve(_ locale: Locale) async throws {
        let reserved = await AssetInventory.reservedLocales
        guard !reserved.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) else { return }
        if reserved.count >= AssetInventory.maximumReservedLocales, let other = reserved.first {
            await AssetInventory.release(reservedLocale: other)
        }
        try await AssetInventory.reserve(locale: locale)
    }
}
