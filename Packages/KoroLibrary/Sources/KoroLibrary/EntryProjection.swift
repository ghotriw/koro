import BookImport
import Foundation

// The projections of stored entries.

// MARK: - Cache

/// Projections kept in memory by content kind, scope, content hash and projection version. Never stored. The bound
/// covers the open chapter, the playing one and their neighbours.
public nonisolated final class ProjectionCache: @unchecked Sendable {
    public struct Key: Hashable, Sendable {
        public var kind: EntryContentKind
        var scope: TextScope
        var contentHash: String
        public var version: Int
    }

    public static let shared = ProjectionCache()

    private let limit: Int
    private let lock = NSLock()
    private var projections: [Key: TextProjection] = [:]
    /// Least recently used first.
    private var order: [Key] = []
    private(set) var hits = 0
    private(set) var misses = 0

    public init(limit: Int = 8) { self.limit = limit }

    public func projection(for key: Key, build: () -> TextProjection) -> TextProjection {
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

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return projections.count
    }

    public func removeAll() {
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
    public var projection: TextProjection {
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
    public var textIdentity: TextIdentity {
        switch contentKind {
        case .markdown: return projection.identity
        case .document, .none:
            return TextIdentity(version: projectionVersion, hash: renderedTextHash) ?? projection.identity
        }
    }

    /// Sets `bodyHash` and the entry's text identity and length from the current body. Call wherever the body is
    /// set; `replaceBody` does it.
    public func recordBodyIdentity() {
        let projection = self.projection
        let hash = FileHashing.sha256(string: body)
        if bodyHash != hash { bodyHash = hash }
        if projectionVersion != TextProjection.version { projectionVersion = TextProjection.version }
        if renderedTextHash != projection.textHash { renderedTextHash = projection.textHash }
        let length = projection.text.utf16.count
        if renderedTextLength != length { renderedTextLength = length }
    }

    /// The current timings moved to an edited text, or nil when none of their words are left in it.
    public func timings(carriedTo text: TextProjection) -> Data? {
        guard timingsAreCurrent else { return nil }
        let carried = WordToken.remapped(tokens, from: projection.text, to: text.text)
        let words = try? JSONDecoder().decode([WordToken].self, from: carried)
        return words?.isEmpty == false ? carried : nil
    }

    /// Whether the entry has word timings made for its text and its audio. Always so with audio (`AudioLibrary`).
    public var timingsAreCurrent: Bool {
        guard tokens != nil, let identity = TextIdentity(version: tokensProjectionVersion, hash: tokensTextHash),
            let audio = audioHash, tokensAudioHash == audio
        else { return false }
        return identity == textIdentity
    }
}

nonisolated extension Note {
    /// The identity of the text the range was made or last re-anchored in; nil until a projection has named it.
    public var textIdentity: TextIdentity? { TextIdentity(version: projectionVersion, hash: renderedTextHash) }

    /// The range in the text with this identity. A note of another identity is not used as it is: it is
    /// re-anchored by its quote (`NoteAnchoring`) or stays unresolved.
    public func range(in identity: TextIdentity) -> NSRange? {
        textIdentity == identity ? range : nil
    }
}
