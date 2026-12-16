import Foundation

/// A voice row is indexed by phoneme scalar count, including symbols skipped by the vocabulary.
public struct TextChunk: Sendable {
    public struct Word: Sendable {
        let text: String
        let phonemes: String
        let whitespace: String

        public init(_ text: String, _ phonemes: String, _ whitespace: String) {
            self.text = text
            self.phonemes = phonemes
            self.whitespace = whitespace
        }
    }

    public enum Failure: Error { case oversizedWord(String), noPhonemes, invalidVoice }
    let words: [Word]
    public let ids: [Int32]
    public let spans: [WordSpan]
    public let phonemeCount: Int

    public func style(from voice: [Float]) throws -> [Float] {
        guard voice.count == 510 * 256 else { throw Failure.invalidVoice }
        let end = phonemeCount * 256
        return Array(voice[(end - 256)..<end])
    }

    /// Prefer sentence boundaries, retaining whitespace only between words within a chunk.
    public static func split(_ words: [Word], vocab: [String: Int32], limit: Int = 126) throws -> [Self] {
        var result: [Self] = []
        var start = 0
        while start < words.count {
            var count = 0, end = start
            var sentenceEnd: Int?
            while end < words.count {
                let word = words[end]
                let next = count + word.phonemes.unicodeScalars.count
                guard next <= min(limit, 510) else { break }
                count = next + word.whitespace.unicodeScalars.count
                end += 1
                if let last = word.phonemes.last, ".!?…".contains(last) { sentenceEnd = end }
            }
            if end < words.count, let sentenceEnd { end = sentenceEnd }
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
