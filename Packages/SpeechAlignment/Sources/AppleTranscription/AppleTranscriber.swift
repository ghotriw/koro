import AVFoundation
import Foundation
import Speech
import SpeechAlignmentCore

/// Hears the words of a recording with Apple's `SpeechTranscriber`, on the device: the sound goes nowhere, and no
/// permission is needed. The system downloads the model of a language, keeps it and shares it between apps.
@available(iOS 26, macOS 26, *)
public enum AppleTranscriber {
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
        case downloadStalled

        public var errorDescription: String? {
            switch self {
            case .unsupported: "Speech recognition does not support this device or language."
            case .modelMissing: "The speech recognition model of this language is not installed."
            case .downloadStalled: "The speech recognition model could not be downloaded."
            }
        }
    }

    public static func readiness(for locale: Locale) async -> Readiness {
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
    public static func installedLocale(language: String, preferred: Locale) async -> Locale? {
        guard SpeechTranscriber.isAvailable else { return nil }
        let installed = await SpeechTranscriber.installedLocales.filter {
            $0.language.languageCode?.identifier == language
        }
        return installed.first { $0.identifier(.bcp47) == preferred.identifier(.bcp47) } ?? installed.first
    }

    /// Returns at once when the model is there. `progress` goes from 0 to 1. The system may wait for a better network
    /// for as long as it takes, so a download that stands still for `patience` is given up; the system may still finish
    /// it later.
    public static func installModel(
        for locale: Locale, patience: Duration = .seconds(60), progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        guard let locale = await supported(locale) else { throw Failure.unsupported }
        try await reserve(locale)
        guard
            let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber(for: locale)])
        else { return }
        try await waitWhileMoving(patience: patience, progress: progress) { report in
            let observation = request.progress.observe(\.fractionCompleted, options: [.initial, .new]) { value, _ in
                report(value.fractionCompleted)
            }
            defer { observation.invalidate() }
            try await request.downloadAndInstall()
        }
    }

    /// Waits for `work` only while it reports something new, and never for work that ignores its cancellation.
    static func waitWhileMoving(
        patience: Duration, progress: @escaping @Sendable (Double) -> Void,
        work: @escaping @Sendable (_ report: @escaping @Sendable (Double) -> Void) async throws -> Void
    ) async throws {
        enum Event: Sendable {
            case moved(Double)
            case finished((any Error)?)
            case tick
        }
        let (events, continuation) = AsyncStream.makeStream(of: Event.self)
        let worker = Task {
            do {
                try await work { continuation.yield(.moved($0)) }
                continuation.yield(.finished(nil))
            } catch {
                continuation.yield(.finished(error))
            }
        }
        let clock = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: min(patience / 4, .seconds(1)))
                continuation.yield(.tick)
            }
        }
        defer {
            clock.cancel()
            worker.cancel()
        }
        var share = -1.0
        var lastMove = ContinuousClock.now
        for await event in events {
            switch event {
            case .moved(let value):
                guard value > share else { continue }
                share = value
                lastMove = .now
                progress(value)
            case .finished(let error):
                try Task.checkCancellation()
                if let error { throw error }
                return
            case .tick:
                if ContinuousClock.now - lastMove > patience { throw Failure.downloadStalled }
            }
        }
        // The stream has no end of its own: this task was cancelled.
        throw CancellationError()
    }

    /// Never downloads: throws `modelMissing` when the model is not installed. `progress` is the share of the recording
    /// heard. Cancel the task to stop.
    public static func transcribe(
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
