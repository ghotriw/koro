import Foundation

/// A voice row is indexed by phoneme scalar count, including symbols skipped by the vocabulary.
public struct TextChunk: Sendable {
    public struct Word: Sendable {
        let text: String
        let phonemes: String
        let whitespace: String

        let sourceEnd: Int

        public init(_ text: String, _ phonemes: String, _ whitespace: String, sourceEnd: Int = 0) {
            self.sourceEnd = sourceEnd
            self.text = text
            self.phonemes = phonemes
            self.whitespace = whitespace
        }
    }

    public enum Failure: Error, LocalizedError {
        case oversizedWord(String)
        case noPhonemes, invalidVoice

        public var errorDescription: String? {
            switch self {
            case .oversizedWord(let word): "The word \"\(word)\" is too long to speak."
            case .noPhonemes: "There is no text to speak."
            case .invalidVoice: "The voice file is damaged."
            }
        }
    }
    let words: [Word]
    public let ids: [Int32]
    public let spans: [WordSpan]
    public let phonemeCount: Int

    public func style(from voice: [Float]) throws -> [Float] {
        guard voice.count == 510 * 256 else { throw Failure.invalidVoice }
        let end = phonemeCount * 256
        return Array(voice[(end - 256)..<end])
    }

    // Misaki may emit "grey", "-", "pink" with a long dash for the middle
    // phoneme. Keep the spelling for UTF-16 lookup and speak a normal word space.
    private static func joiningCompounds(_ tokens: [Word]) -> [Word] {
        var words: [Word] = []
        for next in tokens {
            if words.count >= 2 {
                let joiner = words[words.count - 1]
                let left = words[words.count - 2]
                if ["-", "‐", "‑"].contains(joiner.text),
                    left.whitespace.isEmpty, joiner.whitespace.isEmpty,
                    left.text.last?.isLetter == true, next.text.first?.isLetter == true,
                    !left.phonemes.isEmpty, !next.phonemes.isEmpty
                {
                    words.removeLast(2)
                    words.append(
                        Word(
                            left.text + joiner.text + next.text,
                            left.phonemes + " " + next.phonemes, next.whitespace, sourceEnd: next.sourceEnd))
                    continue
                }
            }
            words.append(next)
        }
        return words
    }

    /// Prefer sentence boundaries, retaining whitespace only between words within a chunk.
    public static func split(_ words: [Word], vocab: [String: Int32], limit: Int = 254) throws -> [Self] {
        let words = joiningCompounds(words)
        var result: [Self] = []
        var start = 0
        while start < words.count {
            var count = 0
            var end = start
            var sentenceEnd: Int?
            var clauseEnd: Int?
            while end < words.count {
                let word = words[end]
                let next = count + word.phonemes.unicodeScalars.count
                guard next <= min(limit, 510) else { break }
                count = next + word.whitespace.unicodeScalars.count
                end += 1
                if let last = word.phonemes.last, ".!?…".contains(last) { sentenceEnd = end }
                // Avoid a long synthesis pause mid-phrase when a nearby clause fits.
                if next >= limit / 2, [",", ";", ":", "—", "–"].contains(word.text) {
                    clauseEnd = end
                }
            }
            if end < words.count, let boundary = sentenceEnd ?? clauseEnd { end = boundary }
            guard end > start else { throw Failure.oversizedWord(words[start].text) }
            var ids: [Int32] = [0]
            var spans: [WordSpan] = []
            var length = 0
            func append(_ string: String) {
                length += string.unicodeScalars.count
                ids += string.unicodeScalars.compactMap { vocab[String($0)] }
            }
            for index in start..<end {
                let word = words[index]
                let first = ids.count
                append(word.phonemes)
                if ids.count > first {
                    spans.append(WordSpan(text: word.text, tokenStart: first, tokenEnd: ids.count))
                }
                if index + 1 < end { append(word.whitespace) }
            }
            if !spans.isEmpty {
                ids.append(0)
                result.append(Self(words: Array(words[start..<end]), ids: ids, spans: spans, phonemeCount: length))
            }
            start = end
        }
        guard !result.isEmpty else { throw Failure.noPhonemes }
        return result
    }
}
