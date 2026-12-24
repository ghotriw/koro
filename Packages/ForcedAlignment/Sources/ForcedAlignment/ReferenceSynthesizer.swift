import Foundation

/// A voice that reads the text for comparison with the recording. `ForcedAlignmentESpeak` has one.
///
/// It needs no beauty, only clear speech at an even pace and the time of each word.
public protocol ReferenceSynthesizer: Sendable {
    /// Speaks the text into an audio file in `directory`, which is empty and is removed after the alignment.
    func synthesize(_ text: String, in directory: URL) async throws -> ReferenceSpeech
}

/// Synthetic speech whose word times are known.
public struct ReferenceSpeech: Sendable {
    public let audio: URL
    /// In the order they are said, inside the text and the audio, or the alignment throws
    /// `AlignmentError.invalidReference`. At least four of five words of the text need a mark.
    public let words: [WordMark]
    /// Optional, by the same rules: with phonemes the ends of words are more exact.
    public let phonemes: [PhonemeMark]

    public init(audio: URL, words: [WordMark], phonemes: [PhonemeMark] = []) {
        self.audio = audio
        self.words = words
        self.phonemes = phonemes
    }
}

/// Where a word begins: its UTF-16 range in the spoken text and the time in seconds.
public struct WordMark: Equatable, Sendable {
    public let range: NSRange
    public let time: Double
    public init(range: NSRange, time: Double) {
        self.range = range
        self.time = time
    }
}

/// Where a phoneme begins, with the UTF-16 range of the word it belongs to, or of a part of that word.
public struct PhonemeMark: Equatable, Sendable {
    public let range: NSRange
    public let time: Double
    /// One that starts with "_" is a pause.
    public let symbol: String
    public init(range: NSRange, time: Double, symbol: String) {
        self.range = range
        self.time = time
        self.symbol = symbol
    }
}
