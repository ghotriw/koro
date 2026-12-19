import AudioProcessing
import Foundation
import SpeechAlignmentCore

public enum BookProgress: Sendable {
    case preparingAudio
    case convertingAudio(fraction: Double, elapsed: TimeInterval)
    case synthesizing
    case alignment(AlignmentProgress)
}

public struct BookAlignment {
    public let result: AlignmentResult
    public let audioURL: URL
    public let wordEventCount: Int
    public let phonemeEventCount: Int
    public let preparationSeconds: Double
    public let synthesisSeconds: Double
    public let alignmentSeconds: Double

    /// The caller owns a fresh working directory and removes it after consuming audioURL.
    public static func run(
        source: URL, transcript: AlignmentTranscript, directory: URL,
        tempo: Double = 1, fineRadius: Double = AlignmentOptions.defaultFineRadiusSeconds,
        cancellation: AlignmentCancellationToken = .init(),
        progress: @escaping @Sendable (BookProgress) -> Void = { _ in }
    ) async throws -> Self {
        let audio = directory.appendingPathComponent("audio.m4a")
        guard !transcript.displayWordRanges.isEmpty, tempo.isFinite, (0.5...2).contains(tempo),
            fineRadius.isFinite, fineRadius > 0,
            !FileManager.default.fileExists(atPath: audio.path)
        else {
            throw AlignmentError.invalidInput(
                "Expected spoken text, valid tempo and radius, and a fresh output directory")
        }
        let cancelled: @Sendable () -> Bool = { cancellation.isCancelled || Task.isCancelled }
        if cancelled() { throw CancellationError() }
        let start = Date()
        progress(.preparingAudio)
        let canCopy = transcript.skipSeconds == 0 && tempo == 1
        let copied = canCopy ? try await AudioConverter.copyIfCompatibleAACM4A(from: source, to: audio) : false
        if !copied {
            let conversionStart = ProcessInfo.processInfo.systemUptime
            try await AlignmentAudioPreparation.prepare(
                sourceURL: source, finalAudioURL: audio,
                skipSeconds: transcript.skipSeconds, tempo: tempo,
                progress: { fraction in
                    progress(
                        .convertingAudio(
                            fraction: fraction, elapsed: ProcessInfo.processInfo.systemUptime - conversionStart))
                }, cancellationCheck: cancelled)
        }
        if cancelled() { throw CancellationError() }
        let prepared = Date()
        progress(.synthesizing)
        let scratch = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let reference = try ESpeakReferenceSynthesizer.synthesize(
            text: transcript.speechText, directory: scratch, cancellation: cancellation)
        if cancelled() { throw CancellationError() }
        let synthesized = Date()
        var options = AlignmentOptions(fineRadiusSeconds: fineRadius)
        options.ignoreRanges = try transcript.alignmentIgnoreRanges(tempo: tempo)
        let result = try SpeechAlignment.align(
            sourceAudioURL: audio, referenceAudioURL: reference.wavURL,
            transcript: transcript, wordMarks: reference.wordMarks, phonemeMarks: reference.phonemeMarks,
            options: options, applyTranscriptAudioDirectives: false,
            progress: { progress(.alignment($0)) })
        if cancelled() { throw CancellationError() }
        return Self(
            result: result, audioURL: audio, wordEventCount: reference.wordMarks.count,
            phonemeEventCount: reference.phonemeMarks.count,
            preparationSeconds: prepared.timeIntervalSince(start),
            synthesisSeconds: synthesized.timeIntervalSince(prepared),
            alignmentSeconds: Date().timeIntervalSince(synthesized))
    }
}
