import Foundation

/// Markdown-clean display text and its TTS-normalized form, with token ranges
/// expressed in the display text's UTF-16 coordinate space.
public struct AlignmentTranscript {
    public let displayText: String
    public let speechText: String
    public let displayWordRanges: [NSRange]

    public static func prepare(markdown: String) throws -> AlignmentTranscript {
        let withoutUnspoken=try removeUnspokenSections(from: markdown)
        let displayText: String
        if let attributed=try? AttributedString(
            markdown: withoutUnspoken,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            displayText=String(attributed.characters)
        } else {
            displayText=withoutUnspoken
        }

        let speechText=normalizeForSpeech(displayText)
        let displayWords=words(displayText)
        let speechWords=words(speechText)
        guard displayWords.count == speechWords.count else {
            throw AlignmentError.invalidInput("Text normalization changed word count; cannot safely map displayed UTF-16 ranges")
        }
        return AlignmentTranscript(displayText: displayText, speechText: speechText,
                                   displayWordRanges: displayWords.map(\.range))
    }

    private init(displayText: String, speechText: String, displayWordRanges: [NSRange]) {
        self.displayText=displayText
        self.speechText=speechText
        self.displayWordRanges=displayWordRanges
    }

    private static func removeUnspokenSections(from text: String) throws -> String {
        let nsText=text as NSString
        let block=try NSRegularExpression(pattern: #"\{unspoken\}.*?\{endunspoken\}"#, options: [.caseInsensitive, .dotMatchesLineSeparators])
        let markers=try NSRegularExpression(pattern: #"\{(?:unspoken|endunspoken)\}"#, options: [.caseInsensitive])
        let matches=block.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        let result=NSMutableString(string: text)
        for match in matches.reversed() {
            let section=nsText.substring(with: match.range)
            let newlines=section.filter(\.isNewline).count
            result.replaceCharacters(in: match.range, with: newlines > 0 ? "\n" : " ")
        }
        let remaining=markers.matches(in: result as String, range: NSRange(location: 0, length: result.length))
        guard remaining.isEmpty else {
            throw AlignmentError.invalidInput("Found an unmatched {unspoken} or {endunspoken} marker")
        }
        return result as String
    }

    private static func normalizeForSpeech(_ text: String) -> String {
        var value=text
        for (source,target) in [("“","\""),("”","\""),("‘","'"),("’","'"),("«","\""),("»","\"")] {
            value=value.replacingOccurrences(of: source, with: target)
        }
        if let punctuation=try? NSRegularExpression(pattern: #"([.!?])(\w)"#) {
            value=punctuation.stringByReplacingMatches(in: value, range: NSRange(value.startIndex...,in:value), withTemplate: "$1 $2")
        }
        if let hyphen=try? NSRegularExpression(pattern: #"(?<=\p{L})-(?=\p{L})"#) {
            value=hyphen.stringByReplacingMatches(in: value, range: NSRange(value.startIndex...,in:value), withTemplate: " ")
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
