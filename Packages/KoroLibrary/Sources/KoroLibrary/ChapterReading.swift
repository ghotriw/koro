import BookImport
import Foundation
import SwiftData

/// Decoded chapter documents, kept by document hash like the projections: the chapter that is open, the one that
/// plays and their neighbours. Never stored.
public nonisolated final class ChapterDocumentCache: @unchecked Sendable {
    public static let shared = ChapterDocumentCache()

    private let limit: Int
    private let lock = NSLock()
    private var documents: [String: ChapterDocument] = [:]
    private var order: [String] = []

    public init(limit: Int = 8) { self.limit = limit }

    public func document(hash: String, decode: () throws -> ChapterDocument) throws -> ChapterDocument {
        lock.lock()
        if let cached = documents[hash] {
            if let index = order.firstIndex(of: hash) {
                order.remove(at: index)
                order.append(hash)
            }
            lock.unlock()
            return cached
        }
        lock.unlock()
        // A damaged document is decoded again on every access: it is rare, and a failure is never cached.
        let decoded = try decode()
        lock.lock()
        defer { lock.unlock() }
        if documents[hash] == nil {
            documents[hash] = decoded
            order.append(hash)
            while order.count > limit { documents[order.removeFirst()] = nil }
        }
        return decoded
    }

    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        documents = [:]
        order = []
    }
}

/// Why a chapter's document cannot be read. It is an error for that chapter alone.
nonisolated enum ChapterDocumentError: Error, LocalizedError, Equatable {
    case missing
    /// The bytes are not the document the entry recorded.
    case hashMismatch
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .missing: "The chapter's document is missing."
        case .hashMismatch: "The chapter's document does not match its recorded hash."
        case .unreadable(let message): message
        }
    }
}

nonisolated extension Entry {
    /// The decoded document of a chapter. Checked against `documentHash` before it is decoded. Throws for a missing,
    /// altered or unreadable document and for one of another schema version, which is never reinterpreted.
    public func chapterDocument() throws -> ChapterDocument {
        guard contentKind == .document, let data = content?.document, let hash = documentHash else {
            throw ChapterDocumentError.missing
        }
        return try ChapterDocumentCache.shared.document(hash: hash) {
            guard FileHashing.sha256(data: data) == hash else { throw ChapterDocumentError.hashMismatch }
            do {
                return try DocumentCodec.decode(data)
            } catch {
                throw ChapterDocumentError.unreadable(error.localizedDescription)
            }
        }
    }

    /// What the reader shows instead of a chapter that cannot be read; nil when it can, or is not a document.
    public var documentProblem: String? {
        guard contentKind == .document else { return nil }
        do {
            _ = try chapterDocument()
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

/// The text a note reference leads to: a detached note of the same chapter, or a block of another chapter.
public nonisolated enum NoteReferenceText {
    @MainActor
    public static func resolve(_ reference: NoteRef, in document: ChapterDocument, context: ModelContext) -> String? {
        let text: String?
        switch reference.target {
        case .local(let id):
            text = (try? document.projection(of: .note(id)))?.text
        case .qualified(let entryID, let anchor):
            guard let id = UUID(uuidString: entryID) else { return nil }
            var descriptor = FetchDescriptor<Entry>(predicate: #Predicate { $0.id == id })
            descriptor.fetchLimit = 1
            guard let entry = try? context.fetch(descriptor).first else { return nil }
            text = block(anchored: anchor, in: entry.projection)
        }
        guard let text, !text.isEmpty else { return nil }
        return text
    }

    /// The text of the block that carries `anchor`, or of the text block at the anchor's place.
    public static func block(anchored anchor: AnchorID, in projection: TextProjection) -> String? {
        let text = projection.text as NSString
        func slice(_ range: UTF16Range) -> String? {
            range.length > 0 && range.upperBound <= text.length ? text.substring(with: range.nsRange) : nil
        }
        if let block = projection.blocks.first(where: { $0.anchor == anchor }), let found = slice(block.range) {
            return found
        }
        guard let offset = projection.anchors[anchor] else { return nil }
        let textBlocks = projection.blocks.filter { $0.kind == .paragraph || $0.kind == .heading }
        if let block = textBlocks.first(where: { $0.range.location <= offset && offset <= $0.range.upperBound }) {
            return slice(block.range)
        }
        return nil
    }
}

/// A note reference found at a tapped place of a chapter's text.
public nonisolated struct TappedNoteReference: Equatable, Sendable {
    public var reference: NoteRef

    public init(reference: NoteRef) {
        self.reference = reference
    }

    /// The note reference whose label covers `offset`, if the chapter has one there.
    public init?(at offset: Int, in entry: Entry) {
        guard entry.contentKind == .document, let document = try? entry.chapterDocument(),
            let inline = entry.projection.inlines.first(where: {
                $0.kind == .noteRef && $0.range.location <= offset && offset < $0.range.upperBound
            }), let reference = document.noteRef(at: inline.path)
        else { return nil }
        self.reference = reference
    }
}
