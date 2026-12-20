import Foundation

/// A word reported by a speech synthesizer, with its interval in the produced audio in seconds.
public struct SynthesizedWord: Equatable, Sendable {
    public let text: String
    public let start: Double
    public let end: Double

    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }
}

/// A word of the source text with its UTF-16 range and interval in the audio.
public struct TimedTextWord: Equatable, Sendable {
    public let word: String
    public let range: NSRange
    public let start: Double
    public let end: Double
}

public enum SynthesizedWordTiming {
    /// Maps synthesizer words onto `text` in reading order and gives the words it did not time
    /// an interval between their timed neighbours. Ranges leave out punctuation around a word.
    /// Times in the result never go backwards and never pass `duration`.
    public static func align(text: String, words: [SynthesizedWord], duration: Double) -> [TimedTextWord] {
        align(text: text, words: words, duration: duration, requireMatch: false)
    }

    /// A complete native group. Both clocks start at the beginning of the synthesis request.
    /// Never interpolate across a group with no usable anchors.
    public static func alignGroup(
        text: String, offset: Int, words: [SynthesizedWord], start: Double, end: Double
    ) -> [TimedTextWord] {
        let local = words.map { SynthesizedWord(text: $0.text, start: $0.start - start, end: $0.end - start) }
        return align(text: text, words: local, duration: end - start, requireMatch: true).map {
            TimedTextWord(
                word: $0.word, range: NSRange(location: offset + $0.range.location, length: $0.range.length),
                start: start + $0.start, end: start + $0.end)
        }
    }

    private static func align(text: String, words: [SynthesizedWord], duration: Double, requireMatch: Bool)
        -> [TimedTextWord]
    {
        var matched: [TimedTextWord] = []
        var cursor = text.startIndex
        var previousEnd = 0.0
        let limit = max(duration, 0)

        for word in words {
            guard let found = findRange(of: word.text, in: text, from: cursor) else { continue }
            let range = trimmingPunctuation(found, in: text)
            let start = min(max(word.start, previousEnd), limit)
            let end = min(max(word.end, start), limit)
            matched.append(
                TimedTextWord(
                    word: String(text[range]), range: NSRange(range, in: text),
                    start: start, end: end))
            previousEnd = end
            cursor = found.upperBound
        }

        if requireMatch && matched.isEmpty { return [] }
        return fillingUntimedWords(in: text, around: matched, duration: duration)
    }

    /// Synthesizers report words with the punctuation that touches them ("worry.”"); the
    /// highlighted word is the part between. A range of punctuation alone is kept as it is.
    private static func trimmingPunctuation(_ range: Range<String.Index>, in text: String) -> Range<String.Index> {
        var lower = range.lowerBound
        var upper = range.upperBound
        while lower < upper, isPunctuation(text[lower]) { lower = text.index(after: lower) }
        while upper > lower, isPunctuation(text[text.index(before: upper)]) { upper = text.index(before: upper) }
        return lower < upper ? lower..<upper : range
    }

    private static func isPunctuation(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { CharacterSet.punctuationCharacters.contains($0) }
    }

    /// How far past the cursor a word is looked for, in characters. A chunk spoken without
    /// timestamps (cut before end of speech) leaves at most one sentence piece, a few hundred
    /// characters, unmatched; a match much further away is a different occurrence.
    static let searchWindow = 2_000

    /// The first whole-word occurrence of `word` in the window after `index`.
    private static func findRange(of word: String, in text: String, from index: String.Index) -> Range<String.Index>? {
        guard !word.isEmpty else { return nil }
        let windowEnd = text.index(index, offsetBy: searchWindow, limitedBy: text.endIndex) ?? text.endIndex
        let window = index..<windowEnd

        var from = index
        while from < windowEnd,
            let range = text.range(
                of: word, options: [.caseInsensitive, .diacriticInsensitive],
                range: from..<windowEnd)
        {
            if isWholeWord(range, in: text) { return range }
            from = text.index(after: range.lowerBound)
        }

        // Typographic quotes, apostrophes and hyphens may differ from the synthesizer's spelling.
        let pattern = NSRegularExpression.escapedPattern(for: word)
            .replacingOccurrences(of: "'", with: "['’‘]")
            .replacingOccurrences(of: "\"", with: "[\"“”«»]")
            .replacingOccurrences(of: " ", with: "[\\s\\-]")
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        for match in regex.matches(in: text, range: NSRange(window, in: text)) {
            if let range = Range(match.range, in: text), isWholeWord(range, in: text) { return range }
        }
        return nil
    }

    /// Whether `range` is not glued to letters or digits on either side.
    private static func isWholeWord(_ range: Range<String.Index>, in text: String) -> Bool {
        let before = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : nil
        let after = range.upperBound < text.endIndex ? text[range.upperBound] : nil
        return !isWordCharacter(before) && !isWordCharacter(after)
    }

    private static func isWordCharacter(_ character: Character?) -> Bool {
        guard let character else { return false }
        return character.isLetter || character.isNumber
    }

    private static func fillingUntimedWords(
        in text: String, around matched: [TimedTextWord], duration: Double
    ) -> [TimedTextWord] {
        let wordPattern = "[\\p{L}\\p{N}]+(?:['’\\-][\\p{L}\\p{N}]+)*"
        guard let regex = try? NSRegularExpression(pattern: wordPattern) else { return matched }
        // Both lists are in text order: walk them together, dropping text words a timed word overlaps.
        var untimed: [NSRange] = []
        var timed = 0
        for range in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range) {
            while timed < matched.count, NSMaxRange(matched[timed].range) <= range.location { timed += 1 }
            let overlaps = timed < matched.count && NSIntersectionRange(matched[timed].range, range).length > 0
            if !overlaps { untimed.append(range) }
        }

        var result: [TimedTextWord] = []
        var run: [NSRange] = []
        var next = 0

        // Splits the gap before `upper` among the collected words in proportion to their length.
        func flush(before upper: Double) {
            guard !run.isEmpty else { return }
            let lower = result.last?.end ?? 0
            let span = max(upper, lower) - lower
            let total = Double(run.reduce(0) { $0 + $1.length })
            var done = 0.0
            for range in run {
                let start = lower + span * done / total
                done += Double(range.length)
                result.append(
                    TimedTextWord(
                        word: (text as NSString).substring(with: range), range: range,
                        start: start, end: lower + span * done / total))
            }
            run.removeAll()
        }

        for word in matched {
            while next < untimed.count, untimed[next].location < word.range.location {
                run.append(untimed[next])
                next += 1
            }
            flush(before: word.start)
            result.append(word)
        }
        run.append(contentsOf: untimed[next...])
        flush(before: max(duration, result.last?.end ?? 0))
        return result
    }
}
