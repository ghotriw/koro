import Foundation

public struct AlignmentTimeRange: Equatable, Sendable {
    public let start: Double
    public let end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }
}

/// Header directives and text prepared for display and speech alignment.
public struct AlignmentTranscript: Sendable {
    public let title: String?
    public let skipSeconds: Double
    /// Ranges use the source timeline after the `{skip: ...}` trim and before tempo adjustment.
    public let ignoreRanges: [AlignmentTimeRange]
    /// Markdown suitable for storage and display in Koro. Its rendered UTF-16 text is
    /// `displayText`, so `displayWordRanges` apply to the reader's cleaned display string.
    public let displayMarkdown: String
    public let displayText: String
    public let speechText: String
    /// One range per displayed spoken word, in UTF-16 coordinates.
    public let displayWordRanges: [NSRange]
    /// One entry per speech word; maps that speech word to `displayWordRanges`.
    /// Multiple speech words may map to one displayed word when speech normalization expands it.
    public let speechWordToDisplayWord: [Int]

    /// Ignore ranges expressed on the tempo-adjusted output timeline.
    public func alignmentIgnoreRanges(tempo: Double = 1) throws -> [AlignmentTimeRange] {
        guard tempo.isFinite, tempo > 0 else {
            throw AlignmentError.invalidInput("Tempo must be finite and positive")
        }
        return ignoreRanges.map { AlignmentTimeRange(start: $0.start / tempo, end: $0.end / tempo) }
    }

    public static func headerTitle(in markdown: String) throws -> String? {
        // Live editing should not normalize and split the whole book on every keystroke.
        var rest = markdown[...]
        while rest.drop(while: { $0.isWhitespace && !$0.isNewline }).first == "{" {
            guard let end = rest.firstIndex(where: { $0.isNewline }) else {
                return try parseHeader(markdown).title
            }
            rest = rest[rest.index(after: end)...]
        }
        guard rest.startIndex != markdown.startIndex else { return nil }
        return try parseHeader(String(markdown[..<rest.startIndex])).title
    }

    public static func decode(_ data: Data) throws -> String {
        let encoding: String.Encoding
        let payload: Data
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            encoding = data.first == 0xFF ? .utf16LittleEndian : .utf16BigEndian
            payload = data.dropFirst(2)
        } else if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            encoding = .utf8
            payload = data.dropFirst(3)
        } else if !data.contains(0) {
            encoding = .utf8
            payload = data
        } else {
            // Without a BOM, require a run of ordinary text in one byte order.
            // A single zero can be part of a CJK scalar or damaged UTF-8.
            let ambiguous = AlignmentError.invalidInput(
                "Cannot determine text encoding. Save the file as UTF-8 or UTF-16 with a BOM."
            )
            guard data.count.isMultiple(of: 2) else { throw ambiguous }
            func hasTextPattern(highByte: Int) -> Bool {
                var count = 0
                var run = 0
                var longest = 0
                for index in stride(from: data.startIndex, to: data.endIndex, by: 2) {
                    let low = data[index + 1 - highByte]
                    if data[index + highByte] == 0,
                        (32...126).contains(low) || low == 9 || low == 10 || low == 13
                    {
                        count += 1
                        run += 1
                        longest = max(longest, run)
                    } else {
                        run = 0
                    }
                }
                return longest >= 3 && count > data.count / 4
            }
            let little = hasTextPattern(highByte: 1)
            let big = hasTextPattern(highByte: 0)
            guard little != big else { throw ambiguous }
            encoding = little ? .utf16LittleEndian : .utf16BigEndian
            payload = data
        }
        guard encoding == .utf8 || payload.count.isMultiple(of: 2),
            let text = String(data: payload, encoding: encoding),
            !text.utf8.contains(where: {
                $0 < 32 && $0 != 9 && $0 != 10 && $0 != 13
            })
        else {
            throw AlignmentError.invalidInput(
                "Save the text as UTF-8 or UTF-16 with a BOM and remove embedded control characters.")
        }
        return text
    }

    public static func prepare(markdown: String) throws -> AlignmentTranscript {
        let header = try parseHeader(markdown)
        let segments = try speechSegments(in: header.body)
        var display = ""
        var speechPieces = [String]()
        var displayRanges = [NSRange]()
        var speechWordMap = [Int]()

        for segment in segments {
            try Task.checkCancellation()
            let rendered = renderMarkdown(segment.text)
            let displayBase = (display as NSString).length
            display += rendered
            guard segment.isSpoken else { continue }

            let normalized = normalizeForSpeech(rendered)
            if !normalized.isEmpty { speechPieces.append(normalized) }

            let mappedStart = speechWordMap.count
            for word in words(rendered) {
                if displayRanges.count.isMultiple(of: 256) { try Task.checkCancellation() }
                let displayWordIndex = displayRanges.count
                displayRanges.append(
                    NSRange(
                        location: displayBase + word.range.location,
                        length: word.range.length))
                let spokenParts = words(normalizeForSpeech(word.text))
                guard !spokenParts.isEmpty else {
                    throw AlignmentError.invalidInput("A displayed word normalized to no speech words")
                }
                speechWordMap.append(contentsOf: repeatElement(displayWordIndex, count: spokenParts.count))
            }

            guard words(normalized).count == speechWordMap.count - mappedStart else {
                throw AlignmentError.invalidInput(
                    "Speech normalization changed word boundaries in a way that cannot be mapped safely")
            }
        }

        let speechText = speechPieces.joined(separator: "\n\n")
        let displayMarkdown = segments.map(\.text).joined()
        guard words(speechText).count == speechWordMap.count else {
            throw AlignmentError.invalidInput("Could not map every spoken word to the displayed text")
        }
        guard renderMarkdown(displayMarkdown) == display else {
            throw AlignmentError.invalidInput("Could not preserve Markdown while mapping displayed word ranges")
        }
        return AlignmentTranscript(
            title: header.title, skipSeconds: header.skipSeconds,
            ignoreRanges: header.ignoreRanges, displayMarkdown: displayMarkdown,
            displayText: display,
            speechText: speechText, displayWordRanges: displayRanges,
            speechWordToDisplayWord: speechWordMap)
    }

    /// A transcript of text that is already what the reader shows (a book chapter's main flow): no header
    /// directives, no Markdown and no unspoken blocks, so every word is spoken and `displayWordRanges` are
    /// UTF-16 ranges in `text` itself.
    public static func prepare(renderedText text: String) throws -> AlignmentTranscript {
        var ranges = [NSRange]()
        var speechWordMap = [Int]()
        for word in words(text) {
            if ranges.count.isMultiple(of: 256) { try Task.checkCancellation() }
            let index = ranges.count
            ranges.append(word.range)
            let spokenParts = words(normalizeForSpeech(word.text))
            guard !spokenParts.isEmpty else {
                throw AlignmentError.invalidInput("A displayed word normalized to no speech words")
            }
            speechWordMap.append(contentsOf: repeatElement(index, count: spokenParts.count))
        }
        // Whole, as `prepare(markdown:)` does per segment, so paragraph breaks reach the synthesizer.
        let speechText = normalizeForSpeech(text)
        guard words(speechText).count == speechWordMap.count else {
            throw AlignmentError.invalidInput("Could not map every spoken word to the displayed text")
        }
        return AlignmentTranscript(
            title: nil, skipSeconds: 0, ignoreRanges: [], displayMarkdown: text, displayText: text,
            speechText: speechText, displayWordRanges: ranges, speechWordToDisplayWord: speechWordMap)
    }

    private init(
        title: String?, skipSeconds: Double, ignoreRanges: [AlignmentTimeRange],
        displayMarkdown: String,
        displayText: String, speechText: String, displayWordRanges: [NSRange],
        speechWordToDisplayWord: [Int]
    ) {
        self.title = title
        self.skipSeconds = skipSeconds
        self.ignoreRanges = ignoreRanges
        self.displayMarkdown = displayMarkdown
        self.displayText = displayText
        self.speechText = speechText
        self.displayWordRanges = displayWordRanges
        self.speechWordToDisplayWord = speechWordToDisplayWord
    }

    private struct Header {
        var title: String?
        var skipSeconds: Double = 0
        var ignoreRanges: [AlignmentTimeRange] = []
        var body: String
    }

    private struct Segment {
        var text: String
        var isSpoken: Bool
    }

    private static func parseHeader(_ text: String) throws -> Header {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.components(separatedBy: "\n")
        var header = Header(body: "")
        var index = 0
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            if let value = quotedValue(line, key: "title") {
                header.title = value
            } else if let value = quotedValue(line, key: "skip") {
                header.skipSeconds = try parseTime(value)
            } else if let value = quotedValue(line, key: "ignore") {
                header.ignoreRanges = try parseTimeRanges(value)
            } else if line.hasPrefix("{title:") || line.hasPrefix("{skip:") || line.hasPrefix("{ignore:") {
                throw AlignmentError.invalidInput("Malformed header directive: \(line)")
            } else {
                break
            }
            index += 1
        }
        lines = Array(lines.dropFirst(index))
        while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeFirst() }
        header.body = lines.joined(separator: "\n")
        return header
    }

    private static func quotedValue(_ line: String, key: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: key)
        guard let regex = try? NSRegularExpression(pattern: "^\\{\\s*\(escaped):\\s*\"([^\"]*)\"\\s*\\}$"),
            let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
            let range = Range(match.range(at: 1), in: line)
        else { return nil }
        return String(line[range])
    }

    private static func parseTime(_ value: String) throws -> Double {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Double($0) }
        guard (1...3).contains(parts.count), numbers.count == parts.count else {
            throw AlignmentError.invalidInput("Invalid time value '\(value)'")
        }
        let seconds: Double
        switch numbers.count {
        case 1: seconds = numbers[0]
        case 2: seconds = numbers[0] * 60 + numbers[1]
        default: seconds = numbers[0] * 3600 + numbers[1] * 60 + numbers[2]
        }
        guard seconds.isFinite, seconds >= 0 else {
            throw AlignmentError.invalidInput("Time must be finite and nonnegative: '\(value)'")
        }
        return seconds
    }

    private static func parseTimeRanges(_ value: String) throws -> [AlignmentTimeRange] {
        try value.split(separator: ",", omittingEmptySubsequences: false).map { item in
            let pieces = item.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            guard pieces.count == 2 else {
                throw AlignmentError.invalidInput("Invalid ignore range '\(item)'; expected start-end")
            }
            let start = try parseTime(String(pieces[0]).trimmingCharacters(in: .whitespaces))
            let end = try parseTime(String(pieces[1]).trimmingCharacters(in: .whitespaces))
            guard end > start else { throw AlignmentError.invalidInput("Ignore range end must be after its start") }
            return AlignmentTimeRange(start: start, end: end)
        }
    }

    private static func speechSegments(in body: String) throws -> [Segment] {
        let normalized = body.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var isSpoken = true
        var segments = [Segment]()

        func append(_ text: String, spoken: Bool) {
            guard !text.isEmpty else { return }
            if let last = segments.last, last.isSpoken == spoken {
                segments[segments.count - 1].text += text
            } else {
                segments.append(Segment(text: text, isSpoken: spoken))
            }
        }

        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            let startsStatic = ["{unspoken}", "[unspoken]", "{static}", "[static]", "{vocabulary}"].contains(lower)
            let endsStatic = ["{endunspoken}", "[/unspoken]", "[endunspoken]", "{endstatic}", "[/static]", "{spoken}"]
                .contains(lower)
            let vocabularyBracket = lower == "[vocabulary]" || lower == "[vocabulary:]"
            let standaloneBracket = trimmed.count > 2 && trimmed.hasPrefix("[") && trimmed.hasSuffix("]")
            let opensBracketBlock = trimmed.hasPrefix("[") && !trimmed.contains("]")
            let closesBracketBlock = trimmed.hasSuffix("]") && !trimmed.contains("[") && !isSpoken

            if startsStatic {
                isSpoken = false
            } else if endsStatic {
                isSpoken = true
            } else if vocabularyBracket {
                append(line + (index < lines.count - 1 ? "\n" : ""), spoken: false)
                isSpoken = false
                continue
            } else if standaloneBracket {
                append(line + (index < lines.count - 1 ? "\n" : ""), spoken: false)
                continue
            } else if opensBracketBlock {
                append(line + (index < lines.count - 1 ? "\n" : ""), spoken: false)
                isSpoken = false
                continue
            } else if closesBracketBlock {
                append(line + (index < lines.count - 1 ? "\n" : ""), spoken: false)
                isSpoken = true
                continue
            } else {
                append(line + (index < lines.count - 1 ? "\n" : ""), spoken: isSpoken)
            }
        }
        guard isSpoken else {
            throw AlignmentError.invalidInput("Found an unmatched static/unspoken block marker")
        }
        return segments
    }

    private static func renderMarkdown(_ text: String) -> String {
        guard
            let attributed = try? AttributedString(
                markdown: text,
                options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            )
        else { return text }
        return String(attributed.characters)
    }

    private static func normalizeForSpeech(_ text: String) -> String {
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
}
