import BookImport
import Foundation

/// The projection version and `renderedTextHash` of one scope's text: what a stored coordinate is made in.
/// See "Text identity" in docs/books-data-model.md.
public nonisolated struct TextIdentity: Equatable, Hashable, Sendable {
    var version: Int
    public var hash: String

    public init(version: Int, hash: String) {
        self.version = version
        self.hash = hash
    }

    /// Nil unless both halves are known.
    public init?(version: Int?, hash: String?) {
        guard let version, let hash else { return nil }
        self.init(version: version, hash: hash)
    }
}

nonisolated extension TextProjection {
    public var identity: TextIdentity { TextIdentity(version: Self.version, hash: textHash) }

    /// The projection of text with no structure: its length and identity are all a caller needs.
    static func plain(_ text: String) -> TextProjection {
        // Without ranges nothing can be invalid.
        (try? TextProjection(text: text)) ?? emptyProjection
    }

    public static let emptyProjection: TextProjection = {
        // The only way this fails is a bug in the initializer, which its tests would show.
        do { return try TextProjection(text: "") } catch { preconditionFailure("\(error)") }
    }()
}

/// What an edit did to a text: a common prefix and suffix, and what lies between them in the old and the new text.
/// Coordinates before the changed middle stay; those after it move by the change in length; those inside it have no
/// counterpart. All in UTF-16.
public nonisolated struct TextEdit: Equatable, Sendable {
    /// The identity of the text before the edit: only coordinates made in it can be mapped.
    var from: TextIdentity
    public var prefix: Int
    var oldLength: Int
    var newLength: Int
    var suffix: Int

    public init(from: TextIdentity, prefix: Int, oldLength: Int, newLength: Int, suffix: Int) {
        self.from = from
        self.prefix = prefix
        self.oldLength = oldLength
        self.newLength = newLength
        self.suffix = suffix
    }

    public init(from identity: TextIdentity, old: String, new: String) {
        let before = Array(old.utf16)
        let after = Array(new.utf16)
        let limit = min(before.count, after.count)
        var prefix = 0
        while prefix < limit && before[prefix] == after[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < limit - prefix && before[before.count - suffix - 1] == after[after.count - suffix - 1] {
            suffix += 1
        }
        self.from = identity
        self.prefix = prefix
        self.suffix = suffix
        oldLength = before.count
        newLength = after.count
    }

    /// Where `range` of the old text is in the new one; nil when the edit touched it.
    func map(_ range: NSRange) -> NSRange? {
        if NSMaxRange(range) <= prefix { return range }
        if range.location >= oldLength - suffix {
            return NSRange(location: range.location + newLength - oldLength, length: range.length)
        }
        return nil
    }
}

// MARK: - Markdown

/// The projection of a Markdown entry, next to `MarkdownTextHelper`, which defines its text. The text is
/// `MarkdownTextHelper.cleanText`; its formatting becomes inline ranges of one paragraph.
public nonisolated enum MarkdownProjection {
    public static func make(body: String) -> TextProjection {
        guard !body.isEmpty else { return .emptyProjection }
        guard
            let parsed = try? AttributedString(
                markdown: body,
                options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else {
            // `cleanText` returns the Markdown itself when it cannot be parsed.
            return paragraph(of: body, inlines: [])
        }
        var text = ""
        var offset = 0
        var inlines: [InlineRange] = []
        for run in parsed.runs {
            let piece = String(parsed[run.range].characters)
            guard !piece.isEmpty else { continue }
            let length = piece.utf16.count
            var marks: Set<Mark> = []
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.stronglyEmphasized) { marks.insert(.strong) }
                if intent.contains(.emphasized) { marks.insert(.emphasis) }
            }
            inlines.append(
                InlineRange(
                    path: [0, inlines.count], kind: .text, range: UTF16Range(location: offset, length: length),
                    marks: marks))
            text += piece
            offset += length
        }
        return paragraph(of: text, inlines: inlines)
    }

    private static func paragraph(of text: String, inlines: [InlineRange]) -> TextProjection {
        guard !text.isEmpty else { return .emptyProjection }
        let block = BlockRange(
            path: [0], kind: .paragraph, range: UTF16Range(location: 0, length: text.utf16.count))
        // An invalid range would drop the formatting, never the text: derived data never prevents reading.
        if let projection = try? TextProjection(text: text, blocks: [block], inlines: inlines) { return projection }
        return .plain(text)
    }
}

nonisolated extension NSRange {
    public func fits(in count: Int) -> Bool {
        location >= 0 && location <= count && length > 0 && length <= count - location
    }
}
