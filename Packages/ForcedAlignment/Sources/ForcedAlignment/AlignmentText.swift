import Foundation

/// A text prepared for alignment: the words to find in the recording, and how the reference voice reads them.
///
/// `ForcedAligner` makes it of a plain string. Make it yourself to leave parts of the text out, or to see its words
/// before aligning.
public struct AlignmentText: Sendable {
    /// The text as given.
    public let text: String
    /// UTF-16 ranges in `text` of the words to align, without the punctuation around them.
    public let wordRanges: [NSRange]
    /// What the reference voice says.
    let spokenText: String
    /// The word of `wordRanges` that each word of `spokenText` belongs to; one may be read as several.
    let wordOfSpokenWord: [Int]

    /// - Parameter spokenRanges: UTF-16 ranges the recording says, in order and apart from each other, such as all
    ///   but the picture captions. Nil when it says the whole text.
    public init(_ text: String, spokenRanges: [NSRange]? = nil) throws {
        let whole = text as NSString
        var pieces: [String] = []
        var ranges: [NSRange] = []
        var map: [Int] = []
        var end = 0
        for spoken in spokenRanges ?? [NSRange(location: 0, length: whole.length)] {
            try Task.checkCancellation()
            guard spoken.location >= end, spoken.length >= 0, spoken.length <= whole.length - spoken.location else {
                throw AlignmentError.invalidInput(
                    "The spoken ranges must be inside the text, in order and apart from each other.")
            }
            end = NSMaxRange(spoken)
            let part = whole.substring(with: spoken)
            // Whole, so that punctuation and paragraph breaks reach the voice.
            let normalized = normalizeForSpeech(part)
            if !normalized.isEmpty { pieces.append(normalized) }
            for word in words(part) {
                if ranges.count.isMultiple(of: 256) { try Task.checkCancellation() }
                let readAs = words(normalizeForSpeech(word.text)).count
                guard readAs > 0 else {
                    throw AlignmentError.invalidInput("The voice has nothing to say for the word “\(word.text)”.")
                }
                map.append(contentsOf: repeatElement(ranges.count, count: readAs))
                ranges.append(NSRange(location: spoken.location + word.range.location, length: word.range.length))
            }
        }
        let spokenText = pieces.joined(separator: "\n\n")
        guard words(spokenText).count == map.count else {
            throw AlignmentError.invalidInput("The spoken words could not be matched to the words of the text.")
        }
        self.text = text
        self.wordRanges = ranges
        self.spokenText = spokenText
        self.wordOfSpokenWord = map
    }
}

private func normalizeForSpeech(_ text: String) -> String {
    var value = text
    let protectedDot = "\u{E000}"
    if let domains = try? NSRegularExpression(pattern: #"[\p{L}\p{N}-]+(?:\.[\p{L}\p{N}-]+)+"#) {
        let ns = value as NSString
        let result = NSMutableString(string: value)
        for match in domains.matches(in: value, range: NSRange(location: 0, length: ns.length)).reversed() {
            let domain = ns.substring(with: match.range).replacingOccurrences(of: ".", with: protectedDot)
            result.replaceCharacters(in: match.range, with: domain)
        }
        value = result as String
    }
    for (source, target) in [("“", "\""), ("”", "\""), ("‘", "'"), ("’", "'"), ("«", "\""), ("»", "\"")] {
        value = value.replacingOccurrences(of: source, with: target)
    }
    if let punctuation = try? NSRegularExpression(pattern: #"([.!?])(\w)"#) {
        value = punctuation.stringByReplacingMatches(
            in: value, range: NSRange(value.startIndex..., in: value), withTemplate: "$1 $2")
    }
    if let hyphen = try? NSRegularExpression(pattern: #"(?<=\p{L})-(?=\p{L})"#) {
        value = hyphen.stringByReplacingMatches(
            in: value, range: NSRange(value.startIndex..., in: value), withTemplate: " ")
    }
    return value.replacingOccurrences(of: protectedDot, with: ".").trimmingCharacters(in: .whitespacesAndNewlines)
}
