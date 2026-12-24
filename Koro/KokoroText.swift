import Foundation
import MisakiKit
import NaturalLanguage

/// What happens to a text before Kokoro speaks it: marks it reads wrong are replaced, the text is cut into pieces, and a
/// piece becomes words with their phonemes.
nonisolated enum KokoroText {
    static func phonemizer(british: Bool, fallback: G2PFallback?) throws -> EnglishG2P {
        // System language assets can be unavailable in the host process.
        try EnglishG2P(british: british, tagger: .bundled, fallback: fallback)
    }

    // Misaki emits "3", ":", "47". A literal colon adds a pause and can
    // become a TextChunk boundary. Keep one source span for timing and lookup.
    static func tokens(_ text: String, g2p: EnglishG2P) -> [MToken] {
        let tokens = g2p.phonemize(text: text).1
        guard text.contains(":") || text.contains(".") else { return tokens }
        var result: [MToken] = []
        var index = 0
        while index < tokens.count {
            let first = tokens[index]
            if first.text.first?.isNumber == true,
                let time = clockTime(in: tokens, at: index)
            {
                let end = tokens[time.last]
                result.append(
                    MToken(
                        text: time.spelling, tokenRange: first.tokenRange.lowerBound..<end.tokenRange.upperBound,
                        whitespace: end.whitespace, phonemes: g2p.phonemize(text: time.reading).0
                    ))
                index = time.last + 1
            } else {
                result.append(first)
                index += 1
            }
        }
        return result
    }

    // Adapt xn-ptts times.rs to Misaki: H:MM is three tokens, H.MMam is one.
    // Keep decimals, ratios with single digits and longer timestamps unchanged.
    private static func clockTime(
        in tokens: [MToken], at start: Int
    ) -> (last: Int, spelling: String, reading: String)? {
        func hasColon(after i: Int) -> Bool {
            i >= 0 && i + 2 < tokens.count && tokens[i].whitespace.isEmpty && tokens[i + 1].text == ":"
                && tokens[i + 1].whitespace.isEmpty && tokens[i + 2].text.first?.isNumber == true
        }

        var spelling = tokens[start].text
        var last = start
        if hasColon(after: start) {
            last += 2
            guard !hasColon(after: start - 2), !hasColon(after: last) else { return nil }
            spelling += ":" + tokens[last].text
        } else if !spelling.contains(".") {
            return nil
        }
        guard let match = spelling.wholeMatch(of: #/([0-9]{1,2})([:.])([0-5][0-9])(AM|PM|am|pm)?/#),
            let hour = Int(match.1), hour < 24, let minute = Int(match.3)
        else { return nil }
        let separate = last + 1 < tokens.count && ["a.m.", "p.m."].contains(tokens[last + 1].text.lowercased())
        if match.4 != nil || separate {
            guard (1...12).contains(hour) else { return nil }
        } else {
            guard match.2 == ":" else { return nil }
            let context = tokens[..<start].suffix(4).map { $0.text + $0.whitespace }.joined()
            let ratio = #/\bratio(?:\s+(?:is|was|of))?\s*[:=]?\s*$/#.ignoresCase()
            if context.firstMatch(of: ratio) != nil { return nil }
        }

        var reading = String(hour)
        if minute > 0 {
            reading += minute < 10 ? " oh \(minute)" : " \(minute)"
        }
        if let suffix = match.4 { reading += " " + suffix.uppercased() }
        return (last, spelling, reading)
    }

    /// G2P runs on one piece at a time, with cancellation checked between pieces. Pieces are
    /// paragraphs; a paragraph over `maxPiece` characters (text without line breaks) becomes
    /// groups of whole sentences. TextChunk splits each piece into model passes by phoneme count.
    static func splitIntoParagraphs(_ text: String, maxPiece: Int = 2000) -> [String] {
        let paragraphs = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !paragraphs.isEmpty else { return [text] }
        return paragraphs.flatMap { paragraph -> [String] in
            guard paragraph.count > maxPiece else { return [paragraph] }
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = paragraph
            var pieces: [String] = []
            var current = ""
            tokenizer.enumerateTokens(in: paragraph.startIndex..<paragraph.endIndex) { range, _ in
                for sentence in boundedSentence(String(paragraph[range]), maxPiece: maxPiece) {
                    if !current.isEmpty, current.count + sentence.count > maxPiece {
                        pieces.append(current.trimmingCharacters(in: .whitespaces))
                        current = ""
                    }
                    current += sentence  // A sentence token keeps its trailing space.
                }
                return true
            }
            if !current.isEmpty { pieces.append(current.trimmingCharacters(in: .whitespaces)) }
            return pieces.filter { !$0.isEmpty }
        }
    }

    /// A sentence over `maxPiece` characters (an unpunctuated transcript) in pieces of at most
    /// `maxPiece`: after the last clause mark followed by a space in the window's second half
    /// (so "1,000" and "12:30" stay whole), else at the last space, else (one word longer than
    /// the window) at the window's end. Linear in the sentence length.
    static func boundedSentence(_ sentence: String, maxPiece: Int) -> [String] {
        var pieces: [String] = []
        var rest = Substring(sentence)
        while true {
            let window = rest.prefix(maxPiece)
            guard window.endIndex < rest.endIndex else { break }
            let half = window.index(window.startIndex, offsetBy: maxPiece / 2)
            var clause: Substring.Index?
            var index = window.endIndex
            while index > half {
                let mark = rest.index(before: index)
                if ",;:—–".contains(rest[mark]), rest[index].isWhitespace {
                    clause = index
                    break
                }
                index = mark
            }
            let cut =
                clause
                ?? window.lastIndex(where: \.isWhitespace).map { window.index(after: $0) }
                ?? window.endIndex
            pieces.append(String(rest[..<cut]))
            rest = rest[cut...]
        }
        if !rest.isEmpty { pieces.append(String(rest)) }
        return pieces
    }

    static func normalize(_ text: String) -> String {
        var normalized = text

        // 1. Replace smart quotes with straight ones
        let replacements = [
            "“": "\"", "”": "\"",
            "‘": "'", "’": "'",
            "«": "\"", "»": "\"",
        ]

        for (target, replacement) in replacements {
            normalized = normalized.replacingOccurrences(of: target, with: replacement)
        }

        // Separate 6a.m. or 3.47P.M. first so the initials rule sees a word boundary.
        normalized = normalized.replacingOccurrences(
            of: #"(\d)(?=(?:[ap]\.m\.|[AP]\.M\.)(?!\w))"#,
            with: "$1 ",
            options: .regularExpression
        )

        // Like xn-ptts, keep inner dots before lowercase letters (domains and
        // emails). Repair Done.Next and Done.123, but leave J.R.R., .5 and 3.14 intact.
        normalized = normalized.replacingOccurrences(
            of: #"""
                (?x)
                (
                    [!?](?=\w)
                  | (?<=\p{L})\.(?=\d)
                  | \.(?=\p{Lu})(?!\p{Lu}\.)
                  | (?<!\b\p{L})\.(?=\p{Lu}\.)
                )
                """#,
            with: "$1 ",
            options: .regularExpression
        )

        // Preserve compound boundaries until TextChunk can group the phonemes.
        return normalized.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
