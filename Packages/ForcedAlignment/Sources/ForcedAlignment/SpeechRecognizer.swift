import Foundation

/// Hears the words of a recording. `ForcedAlignmentApple` has one; any other with word times will do.
public protocol SpeechRecognizer: Sendable {
    /// Returns the words in the order they are said. Words with impossible times are left out. Report progress: a recognizer that shows none for two minutes is
    /// given up.
    func recognize(
        _ audio: URL, progress: @escaping @Sendable (RecognitionProgress) -> Void
    ) async throws -> [HeardWord]
}

/// How far a recognizer is, each from 0 to 1.
public enum RecognitionProgress: Equatable, Sendable {
    case downloadingModel(Double)
    case listening(Double)

    /// With the fraction from 0 to 1, or nil when it is not a number.
    var valid: Self? {
        func limited(_ fraction: Double) -> Double? { fraction.isNaN ? nil : min(1, max(0, fraction)) }
        return switch self {
        case .downloadingModel(let fraction): limited(fraction).map(Self.downloadingModel)
        case .listening(let fraction): limited(fraction).map(Self.listening)
        }
    }
}

/// A word some recognizer heard in the recording, or a few it could not tell apart, in seconds from the start of the
/// file. The times may be coarse: they only show where to look for the word.
public struct HeardWord: Equatable, Sendable {
    public let text: String
    public let start: Double
    public let end: Double
    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }
}
