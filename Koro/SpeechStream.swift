@preconcurrency import AVFoundation
import Foundation
import KoroLibrary
import MisakiKit
import NaturalLanguage

nonisolated enum SpeechStart: Sendable {
    case word(Int)
    case resume(Int)

    func offset(in text: String) throws -> Int {
        let position: Int
        switch self {
        case .word(let value), .resume(let value): position = value
        }
        guard position >= 0, position <= text.utf16.count,
            let index = String.Index(utf16Offset: position, in: text).samePosition(in: text)
        else { throw CocoaError(.fileReadCorruptFile) }
        guard case .word = self, index < text.endIndex else { return position }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        return tokenizer.tokenRange(at: index).lowerBound.utf16Offset(in: text)
    }
}

/// PCM is provisional until the next completion. On cancellation discard only the
/// uncommitted tail. Frames and word times are relative to this call, ranges to the chapter.
nonisolated struct SpeechStream: Sendable {
    struct Group: Sendable {
        let source: Range<Int>
        let frames: Range<Int>
        let words: [WordToken]
    }

    struct Lead: Sendable {
        let seconds: Double
        let rate: Double

        var needsRefill: Bool { seconds <= 60 * rate }
        var full: Bool { seconds >= 120 * rate }
    }

    let audio: @Sendable ([Float]) -> Void
    let completed: @Sendable (Group) -> Void
    /// Current unplayed audio at normal speed and current playback rate.
    let lead: @Sendable () -> Lead
}

/// One serial producer per invocation. Phonon invokes its callbacks synchronously
/// on its worker queue, Kokoro on its engine actor. Read results only after return.
nonisolated final class SpeechOutput: @unchecked Sendable {
    static let sampleRate = 24_000.0
    private let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
    private var file: AVAudioFile?
    let stream: SpeechStream?
    private(set) var frames = 0
    private(set) var end: Int
    private var committedFrames = 0
    private var tokens: [WordToken] = []

    init(stream: SpeechStream, offset: Int) {
        self.stream = stream
        end = offset
    }

    init(url: URL) throws {
        stream = nil
        end = 0
        file = try AVAudioFile(forWriting: url, settings: format.settings)
    }

    func append(_ samples: [Float]) throws {
        guard !samples.isEmpty else { return }
        if let file {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
            buffer.frameLength = buffer.frameCapacity
            samples.withUnsafeBufferPointer {
                buffer.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count)
            }
            try file.write(from: buffer)
        } else {
            stream?.audio(samples)
        }
        frames += samples.count
    }

    func complete(to next: Int, words: [WordToken]) -> Bool {
        defer {
            end = next
            committedFrames = frames
        }
        guard let stream else {
            tokens.append(contentsOf: words)
            return true
        }
        stream.completed(.init(source: end..<next, frames: committedFrames..<frames, words: words))
        return !stream.lead().full
    }

    func finishFile() -> [WordToken] {
        file = nil
        return tokens
    }
}

/// Normalization replaces single UTF-16 quotes, inserts spaces and trims the edges.
/// Walk both strings once. Only inserted spaces consume no source units.
nonisolated struct KokoroSource {
    let text: String
    let normalized: String
    private var cursor: String.Index
    private var original: String.Index

    init(text: String, normalized: String) {
        self.text = text
        self.normalized = normalized
        cursor = normalized.startIndex
        original = text.firstIndex(where: { !$0.isWhitespace }) ?? text.endIndex
    }

    mutating func ends(in chunk: String, tokens: [MToken]) throws -> [Int] {
        guard let range = normalized.range(of: chunk, range: cursor..<normalized.endIndex) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var ends: [Int] = []
        ends.reserveCapacity(tokens.count)
        for token in tokens {
            let distance = chunk.utf8.distance(from: chunk.startIndex, to: token.tokenRange.upperBound)
            let upper = normalized.utf8.index(range.lowerBound, offsetBy: distance)
            while cursor < upper {
                guard original < text.endIndex else { throw CocoaError(.fileReadCorruptFile) }
                if normalized[cursor] != " " || text[original] == " " {
                    text.formIndex(after: &original)
                }
                normalized.formIndex(after: &cursor)
            }
            ends.append(original.utf16Offset(in: text))
        }
        return ends
    }
}
