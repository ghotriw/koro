import BookImport
import Foundation

/// The projection version and `renderedTextHash` of one scope's text: what a stored coordinate is made in.
/// See "Text identity" in docs/books-data-model.md.
nonisolated struct TextIdentity: Equatable, Hashable, Sendable {
    var version: Int
    var hash: String

    init(version: Int, hash: String) {
        self.version = version
        self.hash = hash
    }

    /// Nil unless both halves are known.
    init?(version: Int?, hash: String?) {
        guard let version, let hash else { return nil }
        self.init(version: version, hash: hash)
    }
}

nonisolated extension TextProjection {
    var identity: TextIdentity { TextIdentity(version: Self.version, hash: textHash) }

    /// The projection of text with no structure: its length and identity are all a caller needs.
    static func plain(_ text: String) -> TextProjection {
        // Without ranges nothing can be invalid.
        (try? TextProjection(text: text)) ?? emptyProjection
    }

    static let emptyProjection: TextProjection = {
        // The only way this fails is a bug in the initializer, which its tests would show.
        do { return try TextProjection(text: "") } catch { preconditionFailure("\(error)") }
    }()
}

/// What an edit did to a text: a common prefix and suffix, and what lies between them in the old and the new text.
/// Coordinates before the changed middle stay; those after it move by the change in length; those inside it have no
/// counterpart. All in UTF-16.
nonisolated struct TextEdit: Equatable, Sendable {
    /// The identity of the text before the edit: only coordinates made in it can be mapped.
    var from: TextIdentity
    var prefix: Int
    var oldLength: Int
    var newLength: Int
    var suffix: Int

    init(from identity: TextIdentity, old: String, new: String) {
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
nonisolated enum MarkdownProjection {
    static func make(body: String) -> TextProjection {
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

// MARK: - Cache

/// Projections kept in memory by content kind, scope, content hash and projection version. Never stored. The bound
/// covers the open chapter, the playing one and their neighbours.
nonisolated final class ProjectionCache: @unchecked Sendable {
    struct Key: Hashable {
        var kind: EntryContentKind
        var scope: TextScope
        var contentHash: String
        var version: Int
    }

    static let shared = ProjectionCache()

    private let limit: Int
    private let lock = NSLock()
    private var projections: [Key: TextProjection] = [:]
    /// Least recently used first.
    private var order: [Key] = []
    private(set) var hits = 0
    private(set) var misses = 0

    init(limit: Int = 8) { self.limit = limit }

    func projection(for key: Key, build: () -> TextProjection) -> TextProjection {
        lock.lock()
        if let cached = projections[key] {
            hits += 1
            if let index = order.firstIndex(of: key) {
                order.remove(at: index)
                order.append(key)
            }
            lock.unlock()
            return cached
        }
        misses += 1
        lock.unlock()
        // Built outside the lock: a long chapter takes time, and two builders of one key give equal values.
        let built = build()
        lock.lock()
        defer { lock.unlock() }
        if projections[key] == nil {
            projections[key] = built
            order.append(key)
            while order.count > limit { projections[order.removeFirst()] = nil }
        }
        return built
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return projections.count
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        projections = [:]
        order = []
    }
}

// MARK: - Entry

nonisolated extension Entry {
    /// The main-flow projection of the entry's content. The reader, notes, position and speech read this and never
    /// the body directly. Cached; only a change of content builds it again.
    var projection: TextProjection {
        switch contentKind {
        case .markdown:
            let body = body
            return ProjectionCache.shared.projection(
                for: .init(
                    kind: .markdown, scope: .main, contentHash: FileHashing.sha256(string: body),
                    version: TextProjection.version)
            ) { MarkdownProjection.make(body: body) }
        case .document:
            // A document that cannot be read is an error for its chapter, shown by the reader (`documentProblem`).
            // Its empty text is never cached: the content may arrive or be repaired, and the projection must follow.
            guard let hash = documentHash, let document = try? chapterDocument() else { return .emptyProjection }
            return ProjectionCache.shared.projection(
                for: .init(kind: .document, scope: .main, contentHash: hash, version: TextProjection.version)
            ) { (try? document.projection()) ?? .emptyProjection }
        case .none:
            return .emptyProjection
        }
    }

    /// The identity of the current main flow. For Markdown it is always the projection's, so a stored copy that
    /// fell behind the body can never name a text the entry no longer has; the stored fields are what sync and
    /// backup carry. A document's stored identity is the one import recorded from its projection.
    var textIdentity: TextIdentity {
        switch contentKind {
        case .markdown: return projection.identity
        case .document, .none:
            return TextIdentity(version: projectionVersion, hash: renderedTextHash) ?? projection.identity
        }
    }

    /// Sets `bodyHash` and the entry's text identity and length from the current body. Call wherever the body is
    /// set; `replaceBody` does it.
    func recordBodyIdentity() {
        let projection = self.projection
        let hash = FileHashing.sha256(string: body)
        if bodyHash != hash { bodyHash = hash }
        if projectionVersion != TextProjection.version { projectionVersion = TextProjection.version }
        if renderedTextHash != projection.textHash { renderedTextHash = projection.textHash }
        let length = projection.text.utf16.count
        if renderedTextLength != length { renderedTextLength = length }
    }

    /// Before a text edit that keeps the entry's audio: remaps the timings to the edited text and names them for it,
    /// but only when they are current. Stale timings are left as they are, stale: renaming them would claim a text
    /// and audio they were never made for.
    func carryTimings(toEditedBody newBody: String) {
        let old = projection
        let new = MarkdownProjection.make(body: newBody)
        guard old.textHash != new.textHash, timingsAreCurrent else { return }
        setTimings(WordToken.remapped(tokens, from: old.text, to: new.text), for: new)
    }

    /// Whether the word timings were made for the entry's current text and its current audio. Either identity
    /// missing or different makes them stale.
    var timingsAreCurrent: Bool {
        guard tokens != nil, let identity = TextIdentity(version: tokensProjectionVersion, hash: tokensTextHash),
            let audio = audioHash, tokensAudioHash == audio
        else { return false }
        return identity == textIdentity
    }

    /// Names the text of timings this device computed for `projection`, and the audio the entry has now. Audio
    /// not hashed yet is marked pending, to be named when its hash is computed.
    func setTimings(_ data: Data?, for projection: TextProjection) {
        let audio = audioHash ?? (audioFileURL != nil ? Entry.pendingTimingsAudio : nil)
        setTimings(
            data, projectionVersion: TextProjection.version, textHash: projection.textHash, audioHash: audio)
    }
}

nonisolated extension Note {
    /// The identity of the text the range was made or last re-anchored in; nil until a projection has named it.
    var textIdentity: TextIdentity? { TextIdentity(version: projectionVersion, hash: renderedTextHash) }

    /// The range in the text with this identity. A note of another identity is not used as it is: it is
    /// re-anchored by its quote (`NoteAnchoring`) or stays unresolved.
    func range(in identity: TextIdentity) -> NSRange? {
        textIdentity == identity ? range : nil
    }
}
