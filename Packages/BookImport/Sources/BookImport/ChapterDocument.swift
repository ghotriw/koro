/// Identifies a place inside a chapter that other nodes can point to. Unique within one chapter,
/// across the main flow and every detached note.
public typealias AnchorID = String

/// One chapter as a versioned tree: containers own blocks, text blocks own inline content, text runs carry marks.
/// Child order is reading order. The JSON form is specified in `docs/books-data-model.md#chapter-document-v1`.
///
/// The document keeps no offsets and no generated list labels. `TextProjection` derives both.
public struct ChapterDocument: Equatable, Sendable {
    /// The schema version this code reads and writes. A document of another version is never reinterpreted.
    public static let schemaVersion = 1

    /// The default language of the chapter. Blocks and runs inherit it from the nearest ancestor that sets one.
    public var language: String?
    /// The main flow.
    public var blocks: [Block]
    /// Detached notes by note ID. A note is stored once however many references point to it.
    public var notes: [String: [Block]]

    public init(language: String? = nil, blocks: [Block], notes: [String: [Block]] = [:]) {
        self.language = language
        self.blocks = blocks
        self.notes = notes
    }
}

/// Independent traits of a run. Overlapping marks are the combined set on the shared run.
public enum Mark: String, Codable, CaseIterable, Comparable, Sendable {
    case emphasis
    case strong

    public static func < (lhs: Mark, rhs: Mark) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct Block: Equatable, Sendable {
    public var anchor: AnchorID?
    public var language: String?
    public var content: Content

    public init(anchor: AnchorID? = nil, language: String? = nil, content: Content) {
        self.anchor = anchor
        self.language = language
        self.content = content
    }

    public enum Content: Equatable, Sendable {
        /// A text block. `level` is 1 through 6.
        case heading(level: Int, inlines: [Inline])
        /// A text block.
        case paragraph(inlines: [Inline])
        /// A container.
        case quotation(blocks: [Block])
        /// A container. It stores its kind and start number, never generated labels.
        case list(List)
        /// A non-text object. Its alternative description is not projected.
        case image(Image)
        /// A semantic boundary without printable text.
        case sceneBreak
    }
}

/// How an ordered list numbers its items. Unordered lists ignore it.
public enum ListStyle: String, Codable, Sendable {
    case decimal, lowerAlpha, upperAlpha, lowerRoman, upperRoman
}

public struct List: Equatable, Sendable {
    public var ordered: Bool
    /// The number of the first item of an ordered list. `nil` means 1.
    public var start: Int?
    /// The numbering style. A number a style cannot show, such as 0 in roman, falls back to decimal.
    public var style: ListStyle
    public var items: [ListItem]

    public init(ordered: Bool, start: Int? = nil, style: ListStyle = .decimal, items: [ListItem]) {
        self.ordered = ordered
        self.start = start
        self.style = style
        self.items = items
    }
}

/// Codable by synthesis: `anchor`, `language` and `blocks`, in sorted order by the codec.
public struct ListItem: Codable, Equatable, Sendable {
    public var anchor: AnchorID?
    public var language: String?
    public var blocks: [Block]

    public init(anchor: AnchorID? = nil, language: String? = nil, blocks: [Block]) {
        self.anchor = anchor
        self.language = language
        self.blocks = blocks
    }
}

public struct Image: Equatable, Sendable {
    /// The book-local resource ID. Device paths never appear in a document.
    public var resource: String
    public var alt: String?

    public init(resource: String, alt: String? = nil) {
        self.resource = resource
        self.alt = alt
    }
}

public enum Inline: Equatable, Sendable {
    case text(TextRun)
    case link(Link)
    case noteRef(NoteRef)
    /// Emits one LF.
    case hardBreak
    /// A target inside a text block, such as a note or contents entry that points into a paragraph. It has no text.
    case anchor(AnchorID)
}

public struct TextRun: Equatable, Sendable {
    /// Literal text. The projection never trims, collapses or normalizes it.
    public var text: String
    public var language: String?
    public var marks: Set<Mark>

    public init(_ text: String, language: String? = nil, marks: Set<Mark> = []) {
        self.text = text
        self.language = language
        self.marks = marks
    }
}

/// A link over text runs. Its children are runs only, so links cannot nest.
public struct Link: Equatable, Sendable {
    public var target: LinkTarget
    public var runs: [TextRun]

    public init(target: LinkTarget, runs: [TextRun]) {
        self.target = target
        self.runs = runs
    }
}

public enum LinkTarget: Equatable, Hashable, Sendable {
    case external(url: String)
    /// An anchor in the same chapter.
    case anchor(AnchorID)
    /// Another entry. An omitted anchor means the start of the entry.
    case entry(String, anchor: AnchorID?)
}

public struct NoteRef: Equatable, Sendable {
    /// The visible label, emitted once into the text.
    public var label: String
    public var target: NoteTarget

    public init(label: String, target: NoteTarget) {
        self.label = label
        self.target = target
    }
}

public enum NoteTarget: Equatable, Hashable, Sendable {
    /// A detached note of this chapter, by note ID.
    case local(String)
    /// A block of another entry's main flow, by entry ID and anchor.
    case qualified(entry: String, anchor: AnchorID)
}
