import AudioProcessing
import Foundation
import SpeechAlignmentCore

/// How far a recognizer is, each from 0 to 1.
public enum RecognitionProgress: Equatable, Sendable {
    case downloadingModel(Double)
    case listening(Double)
}

/// Hears the words of an audio file. Alignment only looks at what it returns: when it throws, returns nothing or stops
/// reporting progress, the sound alone decides.
public typealias SpeechRecognizer =
    @Sendable (_ audio: URL, _ progress: @escaping @Sendable (RecognitionProgress) -> Void) async throws -> [HeardWord]

public enum BookProgress: Sendable {
    case preparingAudio
    case convertingAudio(fraction: Double)
    case synthesizing
    /// Reported once everything else waits for the recognizer.
    case recognition(RecognitionProgress)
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
        encoding: AlignmentEncoding? = nil, recognizer: SpeechRecognizer? = nil,
        cancellation: AlignmentCancellationToken = .init(),
        progress: @escaping @Sendable (BookProgress) -> Void = { _ in }
    ) async throws -> Self {
        let audio = directory.appendingPathComponent("audio").appendingPathExtension(
            encoding?.codec.fileExtension ?? "m4a")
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
        let copied =
            canCopy
            ? try await AudioConverter.copyIfCompatibleAACM4A(from: source, to: audio, encoding: encoding) : false
        if !copied {
            try await AlignmentAudioPreparation.prepare(
                sourceURL: source, finalAudioURL: audio, encoding: encoding,
                skipSeconds: transcript.skipSeconds, tempo: tempo,
                progress: { progress(.convertingAudio(fraction: $0)) }, cancellationCheck: cancelled)
        }
        if cancelled() { throw CancellationError() }
        let prepared = Date()
        progress(.synthesizing)
        let scratch = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }

        // The recognizer listens while the reference is spoken and the sound analyzed. An error on this side cancels it.
        let waiting = RecognitionWait { progress(.recognition($0)) }
        async let heardWords = hear(audio, with: recognizer) { waiting.report($0) }

        let reference = try ESpeakReferenceSynthesizer.synthesize(
            text: transcript.speechText, directory: scratch, cancellation: cancellation)
        if cancelled() { throw CancellationError() }
        let synthesized = Date()
        var options = AlignmentOptions(fineRadiusSeconds: fineRadius)
        options.ignoreRanges = try transcript.alignmentIgnoreRanges(tempo: tempo)
        let alignment = try PreparedAlignment(
            sourceAudioURL: audio, referenceAudioURL: reference.wavURL,
            transcript: transcript, wordMarks: reference.wordMarks, phonemeMarks: reference.phonemeMarks,
            options: options, applyTranscriptAudioDirectives: false,
            progress: { progress(.alignment($0)) })
        waiting.begin()
        let heard = await heardWords
        waiting.end()
        if cancelled() { throw CancellationError() }
        let result = try alignment.align(heardWords: heard, progress: { progress(.alignment($0)) })
        if cancelled() { throw CancellationError() }
        return Self(
            result: result, audioURL: audio, wordEventCount: reference.wordMarks.count,
            phonemeEventCount: reference.phonemeMarks.count,
            preparationSeconds: prepared.timeIntervalSince(start),
            synthesisSeconds: synthesized.timeIntervalSince(prepared),
            alignmentSeconds: Date().timeIntervalSince(synthesized))
    }

    private static func hear(
        _ audio: URL, with recognizer: SpeechRecognizer?,
        progress: @escaping @Sendable (RecognitionProgress) -> Void
    ) async -> [HeardWord] {
        guard let recognizer else { return [] }
        // Two minutes without a word: a model may take a while to load, or its download to install.
        let furthest = FurthestProgress()
        let heard = try? await waitWhileMoving(patience: 120) { moved in
            try await recognizer(audio) {
                guard furthest.advances(to: $0) else { return }
                moved()
                progress($0)
            }
        }
        return heard ?? []
    }
}

/// Tells progress from a report that says the same again.
final class FurthestProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var furthest: RecognitionProgress?

    func advances(to progress: RecognitionProgress) -> Bool {
        lock.withLock {
            switch (furthest, progress) {
            case (.downloadingModel(let old), .downloadingModel(let new)), (.listening(let old), .listening(let new)):
                guard new > old else { return false }
            case (.listening, .downloadingModel): return false
            case (nil, _), (.downloadingModel, .listening): break
            }
            furthest = progress
            return true
        }
    }
}

/// Keeps the recognizer's progress to itself while other steps have theirs to show.
private final class RecognitionWait: @unchecked Sendable {
    private let lock = NSLock()
    private let show: @Sendable (RecognitionProgress) -> Void
    private var latest: RecognitionProgress?
    private var isWaiting = false

    init(show: @escaping @Sendable (RecognitionProgress) -> Void) { self.show = show }

    func report(_ progress: RecognitionProgress) {
        lock.withLock {
            latest = progress
            if isWaiting { show(progress) }
        }
    }

    func begin() {
        lock.withLock {
            isWaiting = true
            if let latest { show(latest) }
        }
    }

    func end() { lock.withLock { isWaiting = false } }
}
