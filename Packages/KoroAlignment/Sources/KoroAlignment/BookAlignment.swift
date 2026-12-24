import AudioProcessing
import ForcedAlignment
import ForcedAlignmentESpeak
import Foundation

public enum BookProgress: Equatable, Sendable {
    case preparingAudio
    case convertingAudio(fraction: Double)
    case alignment(AlignmentProgress)
}

/// The final audio of a book and the times of its words.
public struct BookAlignment: Sendable {
    public let words: [AlignedWord]
    public let audioURL: URL
    public let recognition: RecognitionOutcome

    /// Trims, retimes and encodes the audio, then aligns the result. The caller owns a fresh working directory and
    /// removes it after consuming audioURL.
    public static func run(
        source: URL, transcript: AlignmentTranscript, directory: URL,
        tempo: Double = 1, encoding: AlignmentEncoding? = nil, recognizer: (any SpeechRecognizer)? = nil,
        progress: @escaping @Sendable (BookProgress) -> Void = { _ in }
    ) async throws -> Self {
        let audio = directory.appendingPathComponent("audio").appendingPathExtension(
            encoding?.codec.fileExtension ?? "m4a")
        guard !transcript.displayWordRanges.isEmpty, tempo.isFinite, (0.5...2).contains(tempo),
            !FileManager.default.fileExists(atPath: audio.path)
        else {
            throw BookAlignmentError.invalidInput("Expected spoken text, valid tempo, and a fresh output directory")
        }
        try Task.checkCancellation()
        progress(.preparingAudio)
        let canCopy = transcript.skipSeconds == 0 && tempo == 1
        let copied =
            canCopy
            ? try await AudioConverter.copyIfCompatibleAACM4A(from: source, to: audio, encoding: encoding) : false
        if !copied {
            try await AlignmentAudioPreparation.prepare(
                sourceURL: source, finalAudioURL: audio, encoding: encoding,
                skipSeconds: transcript.skipSeconds, tempo: tempo,
                progress: { progress(.convertingAudio(fraction: $0)) })
        }
        try Task.checkCancellation()
        var aligner = ForcedAligner(reference: ESpeakSynthesizer(), recognizer: recognizer)
        aligner.temporaryDirectory = directory
        do {
            let result = try await aligner.align(
                audio: audio, text: transcript.text,
                ignoring: transcript.alignmentIgnoreRanges(tempo: tempo).map { $0.start..<$0.end }
            ) { progress(.alignment($0)) }
            return Self(words: result.words, audioURL: audio, recognition: result.recognition)
        } catch let error as AlignmentError {
            switch error {
            case .unreadText, .spelledOutText:
                throw BookAlignmentError.invalidInput(
                    "\(error.localizedDescription) Alignment supports English only.")
            case .noWords, .invalidReference, .invalidInput: throw error
            }
        }
    }
}
