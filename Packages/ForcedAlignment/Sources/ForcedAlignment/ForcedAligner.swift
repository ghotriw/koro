import Foundation

/// A word of the text and when it is said in the recording, in seconds from the start of the file.
public struct AlignedWord: Codable, Hashable, Sendable {
    public let text: String
    /// UTF-16 range in the text that was aligned; `Range(word.range, in: text)` makes a `String` range of it.
    public let range: NSRange
    public let start: Double
    public let end: Double
    /// The reference voice did not report this word, so its start is a guess between its neighbours.
    public let isEstimated: Bool

    public init(text: String, range: NSRange, start: Double, end: Double, isEstimated: Bool = false) {
        self.text = text
        self.range = range
        self.start = start
        self.end = end
        self.isEstimated = isEstimated
    }
}

/// The words of a text with their times.
public struct Alignment: Sendable {
    /// Every word of `AlignmentText.wordRanges`, in order.
    public let words: [AlignedWord]
    /// Whether a recognizer helped. Without its help the times are less accurate.
    public let recognition: RecognitionOutcome
}

/// What came of the recognizer.
public enum RecognitionOutcome: Sendable {
    /// The aligner has no recognizer.
    case notRequested
    /// It showed where to look. `matched` is the part of the text it heard, from 0 to 1.
    case used(matched: Double)
    /// It heard too little of the text, or gave no usable times: another text, another language or silence.
    case notMatched(share: Double)
    /// It showed no progress for two minutes and was given up.
    case stalled
    /// It threw this error, for example because its model is missing.
    case failed(any Error)

    /// Whether the times were found with its help.
    public var isUsed: Bool { if case .used = self { true } else { false } }
}

public enum AlignmentError: LocalizedError, Equatable {
    /// The text, or its spoken part, has no words.
    case noWords
    /// The reference voice left out too many words of the text.
    case unreadText(spoken: Int, words: Int)
    /// The reference voice spelled the words letter by letter, as it does with a script it does not know.
    case spelledOutText
    /// The reference voice gave marks that cannot be right. The message says which.
    case invalidReference(String)
    case invalidInput(String)

    public var errorDescription: String? {
        switch self {
        case .noWords: "The text has no words to align."
        case .unreadText(let spoken, let words):
            "The reference voice could not read this text: it spoke only \(spoken) of \(words) words."
        case .spelledOutText: "The reference voice could not read this text: it spelled the words letter by letter."
        case .invalidReference(let message): "The reference voice gave wrong marks: \(message)."
        case .invalidInput(let message): message
        }
    }
}

/// What an alignment is doing. Fractions go from 0 to 1.
public enum AlignmentProgress: Equatable, Sendable {
    case synthesizingReference
    case analyzingReference
    case analyzingRecording
    /// The recognizer works alongside the other steps. This is reported once they all wait for it.
    case recognizing(RecognitionProgress)
    /// Looks for the text in the whole recording. Left out when the heard words already say where it is.
    case searching(Double)
    /// Finds the exact time of every word.
    case refining(Double)
}

/// Finds when each word of a text is said in a recording of it.
///
/// A synthetic voice reads the text, and its speech, whose word times are known, is matched to the recording. A
/// recognizer is optional: the words it hears show where to look, which makes the result more accurate.
public struct ForcedAligner: Sendable {
    public var reference: any ReferenceSynthesizer
    /// When it fails, hears another text or makes no progress for two minutes, the sound alone decides, and
    /// `Alignment.recognition` says so.
    public var recognizer: (any SpeechRecognizer)?
    /// Where each run makes a folder for the reference speech. The run removes it.
    public var temporaryDirectory = FileManager.default.temporaryDirectory

    var options = AlignmentOptions()
    /// Everything the algorithm reports, for tests and experiments.
    var onEvent: AlignmentEventHandler?

    public init(reference: any ReferenceSynthesizer, recognizer: (any SpeechRecognizer)? = nil) {
        self.reference = reference
        self.recognizer = recognizer
    }

    /// Aligns a recording that says the whole text. See `align(audio:text:ignoring:progress:)`.
    public func align(
        audio: URL, text: String, ignoring ignoredTimes: [Range<Double>] = [],
        progress: @escaping @Sendable (AlignmentProgress) -> Void = { _ in }
    ) async throws -> Alignment {
        try await align(audio: audio, text: AlignmentText(text), ignoring: ignoredTimes, progress: progress)
    }

    /// Finds the time of every word of `text.wordRanges`. Cancel the task to stop.
    ///
    /// - Parameters:
    ///   - audio: A file `AVAudioFile` can read.
    ///   - ignoredTimes: Parts of the recording that are not in the text, in seconds. `90..<.infinity` is the rest.
    ///   - progress: Called from any thread.
    public func align(
        audio: URL, text: AlignmentText, ignoring ignoredTimes: [Range<Double>] = [],
        progress: @escaping @Sendable (AlignmentProgress) -> Void = { _ in }
    ) async throws -> Alignment {
        let (result, hearing) = try await alignment(
            audio: audio, text: text, ignoring: ignoredTimes, progress: progress)
        let estimated = Set(result.interpolatedWordIndices)
        let words = result.tokens.enumerated().map { index, token in
            AlignedWord(
                text: token.word, range: token.range, start: token.startTime, end: token.endTime,
                isEstimated: estimated.contains(index))
        }
        let recognition: RecognitionOutcome =
            switch hearing {
            case .none: .notRequested
            case .failure(is StoodStill): .stalled
            case .failure(let error): .failed(error)
            case .success:
                result.isHeardUsed
                    ? .used(matched: result.heardShare ?? 0) : .notMatched(share: result.heardShare ?? 0)
            }
        return Alignment(words: words, recognition: recognition)
    }

    func alignment(
        audio: URL, text: AlignmentText, ignoring ignoredTimes: [Range<Double>],
        progress: @escaping @Sendable (AlignmentProgress) -> Void
    ) async throws -> (result: AlignmentResult, hearing: Result<[HeardWord], any Error>?) {
        try Task.checkCancellation()
        guard !text.wordRanges.isEmpty else { throw AlignmentError.noWords }
        progress(.synthesizingReference)
        let scratch = temporaryDirectory.appendingPathComponent(
            "ForcedAlignment-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        // The recognizer listens while the reference is spoken and the sound analyzed. An error on this side cancels it.
        let waiting = RecognitionWait { progress(.recognizing($0)) }
        async let hearing = hear(audio) { waiting.report($0) }

        let speech = try await reference.synthesize(text.spokenText, in: scratch)
        try Task.checkCancellation()
        var options = options
        options.ignoreRanges += ignoredTimes
        let steps = StepProgress(report: progress, onEvent: onEvent)
        let prepared = try PreparedAlignment(
            sourceAudioURL: audio, referenceAudioURL: speech.audio, text: text, wordMarks: speech.words,
            phonemeMarks: speech.phonemes, options: options, progress: { steps.handle($0) })
        waiting.begin()
        let heard = await hearing
        waiting.end()
        try Task.checkCancellation()
        let result = try prepared.align(heardWords: (try? heard?.get()) ?? [], progress: { steps.handle($0) })
        try Task.checkCancellation()
        return (result, heard)
    }

    private func hear(
        _ audio: URL, progress: @escaping @Sendable (RecognitionProgress) -> Void
    ) async -> Result<[HeardWord], any Error>? {
        guard let recognizer else { return nil }
        // Two minutes without a word: a model may take a while to load, or its download to install.
        let furthest = FurthestProgress()
        do {
            return .success(
                try await waitWhileMoving(patience: 120) { moved in
                    try await recognizer.recognize(audio) {
                        guard let step = $0.valid, furthest.advances(to: step) else { return }
                        moved()
                        progress(step)
                    }
                })
        } catch {
            return .failure(error)
        }
    }
}

/// Makes the caller's progress of what the algorithm reports.
private final class StepProgress: @unchecked Sendable {
    private let lock = NSLock()
    private let report: @Sendable (AlignmentProgress) -> Void
    private let onEvent: AlignmentEventHandler?
    private var isRefining = false

    init(report: @escaping @Sendable (AlignmentProgress) -> Void, onEvent: AlignmentEventHandler?) {
        self.report = report
        self.onEvent = onEvent
    }

    func handle(_ event: AlignmentEvent) {
        onEvent?(event)
        switch event {
        case .diagnostic: break
        case .referenceFeatures: report(.analyzingReference)
        case .sourceFeatures: report(.analyzingRecording)
        case .coarsePass: report(.searching(0))
        case .finePass:
            lock.withLock { isRefining = true }
            report(.refining(0))
        case .forward(let row, let total):
            guard total > 0 else { return }
            let fraction = Double(row) / Double(total)
            report(lock.withLock { isRefining } ? .refining(fraction) : .searching(fraction))
        }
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
