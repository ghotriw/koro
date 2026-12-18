import Foundation

/// A book's ID of a chapter. Temporary: the app replaces it with the entry ID when it saves the book. Chapter links
/// inside the document (`LinkTarget.entry`, `NoteTarget.qualified`, contents targets, source references) use it.
public typealias ChapterID = String

/// A book's ID of a resource. Temporary and book-local, like `ChapterID`.
public typealias ResourceID = String

/// Everything an importer produces, independent of the source format. See `docs/books-data-model.md#bookdocument`.
///
/// The importer computes no offsets and writes no Markdown: text, ranges and anchors come from `TextProjection`.
public struct BookDocument: Equatable, Sendable {
    public var metadata: BookMetadata
    /// The cover, a resource of the book.
    public var cover: ResourceID?
    /// The tree of contents. Empty when the source has none; the chapter list always works.
    public var contents: [ContentsItem]
    /// Chapters in reading order. One chapter per source document of the reading order, text outside the contents included.
    public var chapters: [Chapter]
    /// Images and other files the chapters and the cover refer to, each stored once.
    public var resources: [Resource]
    /// Where each source path and fragment went.
    public var sourceReferences: [SourceReference]
    public var source: SourceDescriptor

    public init(
        metadata: BookMetadata,
        cover: ResourceID? = nil,
        contents: [ContentsItem] = [],
        chapters: [Chapter],
        resources: [Resource] = [],
        sourceReferences: [SourceReference] = [],
        source: SourceDescriptor
    ) {
        self.metadata = metadata
        self.cover = cover
        self.contents = contents
        self.chapters = chapters
        self.resources = resources
        self.sourceReferences = sourceReferences
        self.source = source
    }
}

public struct BookMetadata: Equatable, Sendable {
    public var title: String
    public var credits: [Credit]
    /// The default language of the book, as declared by the source (a BCP 47 tag).
    public var language: String?

    public init(title: String, credits: [Credit] = [], language: String? = nil) {
        self.title = title
        self.credits = credits
        self.language = language
    }
}

/// A name with a role. Roles are `author`, `editor`, `translator`, `illustrator`, `narrator`, `publisher` and
/// `contributor`; a source role without a name of its own keeps its code (`ctb`, `adp`).
public struct Credit: Equatable, Sendable {
    public var name: String
    public var role: String

    public init(name: String, role: String) {
        self.name = name
        self.role = role
    }
}

public struct Chapter: Equatable, Sendable {
    public var id: ChapterID
    /// The title the contents give the chapter's first target, else its first heading. `nil` when it has neither.
    public var title: String?
    /// `false` for a source document the format marks as auxiliary (EPUB `linear="no"`). It keeps its place in the order.
    public var isPrimary: Bool
    public var document: ChapterDocument

    public init(id: ChapterID, title: String?, isPrimary: Bool = true, document: ChapterDocument) {
        self.id = id
        self.title = title
        self.isPrimary = isPrimary
        self.document = document
    }
}

/// An item of the contents: a label, an optional target and ordered children. A group has children without a target.
public struct ContentsItem: Equatable, Sendable {
    public var label: String
    public var target: ContentsTarget?
    public var children: [ContentsItem]

    public init(label: String, target: ContentsTarget? = nil, children: [ContentsItem] = []) {
        self.label = label
        self.target = target
        self.children = children
    }
}

/// An entry and an anchor inside it. An omitted anchor means the start of the entry.
public struct ContentsTarget: Equatable, Hashable, Sendable {
    public var chapter: ChapterID
    public var anchor: AnchorID?

    public init(chapter: ChapterID, anchor: AnchorID? = nil) {
        self.chapter = chapter
        self.anchor = anchor
    }
}

public struct Resource: Equatable, Sendable {
    public var id: ResourceID
    public var mediaType: String
    /// SHA-256 of `data` in lowercase hex.
    public var hash: String
    public var data: Data

    public init(id: ResourceID, mediaType: String, hash: String, data: Data) {
        self.id = id
        self.mediaType = mediaType
        self.hash = hash
        self.data = data
    }
}

/// Where a source location went: a path inside the source file and an optional fragment lead to a chapter and an
/// anchor in it, or to a detached note of that chapter. Several fragments can lead to one anchor.
public struct SourceReference: Equatable, Sendable {
    public var path: String
    public var fragment: String?
    public var chapter: ChapterID
    /// An anchor in the chapter's main flow. `nil` means the start of the chapter.
    public var anchor: AnchorID?
    /// The detached note the fragment names. Then `anchor` is `nil`.
    public var note: String?

    public init(path: String, fragment: String? = nil, chapter: ChapterID, anchor: AnchorID? = nil, note: String? = nil)
    {
        self.path = path
        self.fragment = fragment
        self.chapter = chapter
        self.anchor = anchor
        self.note = note
    }
}

public struct SourceDescriptor: Equatable, Sendable {
    /// `epub`.
    public var format: String
    /// SHA-256 of the source file in lowercase hex.
    public var fileHash: String
    /// Informational: books of an older importer stay valid documents of their schema.
    public var importerVersion: Int

    public init(format: String, fileHash: String, importerVersion: Int) {
        self.format = format
        self.fileHash = fileHash
        self.importerVersion = importerVersion
    }
}

/// A structural problem of a whole book that the types cannot rule out.
public enum BookIssue: Equatable, Sendable {
    case duplicateChapterID(ChapterID)
    case chapterIssue(ChapterID, DocumentIssue)
    /// A link, note reference or contents target names a chapter the book does not have.
    case missingChapter(ChapterID)
    /// A target names an anchor the chapter's main flow does not have.
    case missingAnchor(ChapterID, AnchorID)
    case missingResource(ResourceID)
    case resourceHashMismatch(ResourceID)
}

extension BookDocument {
    /// Structural problems, including links that point nowhere. A finished import has none. An image node whose
    /// resource the source file lacks is not an issue here: the import report lists it and the node keeps its alt text.
    public func issues() -> [BookIssue] {
        var issues: [BookIssue] = []
        var anchors: [ChapterID: Set<AnchorID>] = [:]
        var seen: Set<ChapterID> = []
        for chapter in chapters {
            if !seen.insert(chapter.id).inserted { issues.append(.duplicateChapterID(chapter.id)) }
            anchors[chapter.id] = chapter.document.mainFlowAnchors()
        }
        func check(_ chapter: ChapterID, _ anchor: AnchorID?) {
            guard let known = anchors[chapter] else { return issues.append(.missingChapter(chapter)) }
            if let anchor, !known.contains(anchor) { issues.append(.missingAnchor(chapter, anchor)) }
        }
        func walk(_ items: [ContentsItem]) {
            for item in items {
                if let target = item.target { check(target.chapter, target.anchor) }
                walk(item.children)
            }
        }
        walk(contents)
        let resourceIDs = Set(resources.map(\.id))
        if let cover, !resourceIDs.contains(cover) { issues.append(.missingResource(cover)) }
        for resource in resources where Self.hash(resource.data) != resource.hash {
            issues.append(.resourceHashMismatch(resource.id))
        }
        for chapter in chapters {
            for issue in chapter.document.issues() { issues.append(.chapterIssue(chapter.id, issue)) }
            chapter.document.forEachTarget { target in
                switch target {
                case .entry(let id, let anchor): check(id, anchor)
                case .qualified(let id, let anchor): check(id, anchor)
                case .anchor(let anchor): check(chapter.id, anchor)
                default: break
                }
            }
        }
        for reference in sourceReferences { check(reference.chapter, reference.anchor) }
        return issues
    }
}
