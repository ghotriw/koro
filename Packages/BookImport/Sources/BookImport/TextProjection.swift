import CryptoKit
import Foundation

/// A text scope: the main flow, or one detached note. Each has its own text and its own coordinates.
public enum TextScope: Hashable, Sendable {
    case main
    case note(String)
}

/// A half-open range in UTF-16 code units of a scope's text.
public struct UTF16Range: Hashable, Sendable {
    public var location: Int
    public var length: Int
    public var upperBound: Int { location + length }

    public init(location: Int, length: Int) {
        self.location = location
        self.length = length
    }

    public var nsRange: NSRange { NSRange(location: location, length: length) }
}

/// Identifies a node inside one scope by child indices from the scope's top-level blocks: a block is `[2]`,
/// the second item of a list at `[2]` is `[2, 1]`, its first block `[2, 1, 0]` and that block's third
/// inline `[2, 1, 0, 2]`. Coincident objects, such as an image and the paragraph after it, stay distinct.
public typealias NodePath = [Int]

public enum BlockKind: String, Sendable {
    case heading, paragraph, quotation, list, listItem, image, sceneBreak
}

/// A block's range. Text blocks cover their text, including an ordered list label and hard breaks, but not the
/// separator before them. A container spans its text descendants, or is empty at the current offset without any.
/// An image or scene break is empty at the current offset.
public struct BlockRange: Equatable, Sendable {
    public var path: NodePath
    public var kind: BlockKind
    public var range: UTF16Range
    public var anchor: AnchorID?

    public init(path: NodePath, kind: BlockKind, range: UTF16Range, anchor: AnchorID? = nil) {
        self.path = path
        self.kind = kind
        self.range = range
        self.anchor = anchor
    }
}

public enum InlineKind: String, Sendable {
    case text, link, noteRef, hardBreak
    /// An empty range at an inline anchor.
    case anchor
    /// The generated number of an ordered list item, such as `3. `. Its path is the list item's.
    case listLabel
}

/// An inline node's range. A link has its own entry that spans the entries of its runs. The label of an ordered list
/// item is an entry of its own, before the inlines of the item's first text block.
public struct InlineRange: Equatable, Sendable {
    public var path: NodePath
    public var kind: InlineKind
    public var range: UTF16Range
    /// The marks of a text run; empty for every other kind.
    public var marks: Set<Mark>

    public init(path: NodePath, kind: InlineKind, range: UTF16Range, marks: Set<Mark> = []) {
        self.path = path
        self.kind = kind
        self.range = range
        self.marks = marks
    }
}

/// The text of one scope with every range in it, produced by one traversal so they cannot diverge.
/// Rules: docs/books-data-model.md#projection-v1-rules.
public struct TextProjection: Equatable, Sendable {
    /// The projection version. A stored coordinate is portable only between equal `version` and `textHash`.
    public static let version = 1

    public let scope: TextScope
    public let text: String
    /// Containers, text blocks and non-text objects in reading order, a container before its descendants.
    public let blocks: [BlockRange]
    /// Inline nodes in reading order, a link before its runs.
    public let inlines: [InlineRange]
    /// The offset of each anchor: the start of its block or list item, or the place of an inline anchor. When an
    /// anchor repeats, the first node in reading order owns it.
    public let anchors: [AnchorID: Int]
    /// The `renderedTextHash`: SHA-256 of the exact UTF-8 text, as lowercase hex.
    public let textHash: String

    public enum ProjectionError: Error, Equatable, Sendable {
        case missingNote(String)
        /// A block, inline or anchor lies outside the text.
        case rangeOutOfBounds
        /// A boundary falls inside a surrogate pair.
        case rangeSplitsScalar
        /// Two blocks that are not ancestor and descendant share text.
        case blocksOverlap
        /// A block's range is not inside its container's.
        case blockOutsideContainer
    }

    /// A projection from a text and its ranges, for content that is not a `ChapterDocument` (a Markdown entry).
    /// The initializer computes `textHash` itself and checks every range, so a caller cannot supply a hash or
    /// an invalid coordinate. Block ranges follow the block tree, as the document projection builds them: a
    /// container may contain its descendants' ranges, and no other two blocks share text. Throws
    /// `ProjectionError` for the first violation.
    public init(
        scope: TextScope = .main, text: String, blocks: [BlockRange] = [], inlines: [InlineRange] = [],
        anchors: [AnchorID: Int] = [:]
    ) throws {
        let units = Array(text.utf16)
        func check(_ offset: Int) throws {
            guard offset >= 0, offset <= units.count else { throw ProjectionError.rangeOutOfBounds }
            // A boundary between a high and a low surrogate splits a scalar.
            if offset > 0, offset < units.count, UTF16.isLeadSurrogate(units[offset - 1]),
                UTF16.isTrailSurrogate(units[offset])
            {
                throw ProjectionError.rangeSplitsScalar
            }
        }
        func check(_ range: UTF16Range) throws {
            guard range.location >= 0, range.length >= 0 else { throw ProjectionError.rangeOutOfBounds }
            let (end, overflow) = range.location.addingReportingOverflow(range.length)
            guard !overflow else { throw ProjectionError.rangeOutOfBounds }
            try check(range.location)
            try check(end)
        }
        for block in blocks { try check(block.range) }
        for inline in inlines { try check(inline.range) }
        for offset in anchors.values { try check(offset) }
        try Self.checkTree(blocks)

        self.scope = scope
        self.text = text
        self.blocks = blocks
        self.inlines = inlines
        self.anchors = anchors
        self.textHash = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Descendants lie inside their containers; no other two blocks with text overlap.
    private static func checkTree(_ blocks: [BlockRange]) throws {
        var byPath: [NodePath: UTF16Range] = [:]
        for block in blocks { byPath[block.path] = block.range }
        for block in blocks where block.range.length > 0 {
            var ancestor = block.path
            while !ancestor.isEmpty {
                ancestor.removeLast()
                if let outer = byPath[ancestor],
                    outer.location > block.range.location || outer.upperBound < block.range.upperBound
                {
                    throw ProjectionError.blockOutsideContainer
                }
            }
        }
        // Sweep with a stack of open ranges: whatever starts inside the top one must end inside it and be its
        // descendant.
        let ordered = blocks.filter { $0.range.length > 0 }.sorted {
            ($0.range.location, -$0.range.upperBound, $0.path.count)
                < ($1.range.location, -$1.range.upperBound, $1.path.count)
        }
        var open: [BlockRange] = []
        for block in ordered {
            while let top = open.last, top.range.upperBound <= block.range.location { open.removeLast() }
            if let top = open.last {
                guard block.range.upperBound <= top.range.upperBound,
                    block.path.count > top.path.count, block.path.starts(with: top.path)
                else { throw ProjectionError.blocksOverlap }
            }
            open.append(block)
        }
    }

    public init(document: ChapterDocument, scope: TextScope = .main) throws {
        let roots: [Block]
        switch scope {
        case .main:
            roots = document.blocks
        case .note(let id):
            guard let note = document.notes[id] else { throw ProjectionError.missingNote(id) }
            roots = note
        }
        var builder = Builder()
        builder.visit(roots, parent: [])
        self.scope = scope
        self.text = builder.text
        self.blocks = builder.blocks
        self.inlines = builder.inlines
        var anchors: [AnchorID: Int] = [:]
        for (id, offset) in builder.anchorSlots where anchors[id] == nil { anchors[id] = offset }
        self.anchors = anchors
        self.textHash = SHA256.hash(data: Data(builder.text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

extension ChapterDocument {
    /// Every scope of the chapter: the main flow, then the notes by ID.
    public var scopes: [TextScope] { [.main] + notes.keys.sorted().map(TextScope.note) }

    public func projection(of scope: TextScope = .main) throws -> TextProjection {
        try TextProjection(document: self, scope: scope)
    }
}

private struct Builder {
    var text = ""
    /// The current offset: UTF-16 length of `text`. The LF before the next text block is not emitted yet.
    var offset = 0
    var blocks: [BlockRange] = []
    var inlines: [InlineRange] = []
    var hasTextBlock = false
    /// Ordered list labels waiting for the first text block of their item.
    var pendingLabels: [(label: String, path: NodePath)] = []
    /// Anchors in reading order. A container's slot is filled in when its extent is known.
    var anchorSlots: [(id: AnchorID, offset: Int)] = []
    /// Start of every text block so far, and the end of the last one, to size containers.
    var leafStarts: [Int] = []
    var lastLeafEnd = 0

    mutating func visit(_ blocks: [Block], parent: NodePath) {
        for (index, block) in blocks.enumerated() {
            let path = parent + [index]
            switch block.content {
            case .heading(_, let inlines):
                textBlock(.heading, block.anchor, path, inlines)
            case .paragraph(let inlines):
                textBlock(.paragraph, block.anchor, path, inlines)
            case .quotation(let children):
                container(.quotation, block.anchor, path) { $0.visit(children, parent: path) }
            case .list(let list):
                container(.list, block.anchor, path) { builder in
                    let first = list.start ?? 1
                    for (itemIndex, item) in list.items.enumerated() {
                        let itemPath = path + [itemIndex]
                        builder.container(.listItem, item.anchor, itemPath) { builder in
                            let mark = builder.pendingLabels.count
                            if list.ordered {
                                // Wraps: a document from elsewhere may start near `Int.max`.
                                let number = ListNumbering.format(first &+ itemIndex, list.style)
                                builder.pendingLabels.append(("\(number). ", itemPath))
                            }
                            builder.visit(item.blocks, parent: itemPath)
                            // An item without any text block emits no label.
                            if builder.pendingLabels.count > mark { builder.pendingLabels.removeSubrange(mark...) }
                        }
                    }
                }
            case .image:
                object(.image, block.anchor, path)
            case .sceneBreak:
                object(.sceneBreak, block.anchor, path)
            }
        }
    }

    private mutating func append(_ string: String) {
        text += string
        offset += string.utf16.count
    }

    private mutating func register(_ anchor: AnchorID?) -> Int? {
        guard let anchor else { return nil }
        anchorSlots.append((anchor, offset))
        return anchorSlots.count - 1
    }

    private mutating func object(_ kind: BlockKind, _ anchor: AnchorID?, _ path: NodePath) {
        _ = register(anchor)
        blocks.append(
            BlockRange(path: path, kind: kind, range: UTF16Range(location: offset, length: 0), anchor: anchor))
    }

    private mutating func container(
        _ kind: BlockKind, _ anchor: AnchorID?, _ path: NodePath, _ body: (inout Builder) -> Void
    ) {
        let slot = blocks.count
        let leavesBefore = leafStarts.count
        let anchorSlot = register(anchor)
        blocks.append(
            BlockRange(path: path, kind: kind, range: UTF16Range(location: offset, length: 0), anchor: anchor))
        body(&self)
        if leafStarts.count > leavesBefore {
            let start = leafStarts[leavesBefore]
            blocks[slot].range = UTF16Range(location: start, length: lastLeafEnd - start)
            if let anchorSlot { anchorSlots[anchorSlot].offset = start }
        }
    }

    private mutating func textBlock(_ kind: BlockKind, _ anchor: AnchorID?, _ path: NodePath, _ content: [Inline]) {
        if hasTextBlock { append("\n") }
        hasTextBlock = true
        let start = offset
        _ = register(anchor)
        for (label, itemPath) in pendingLabels {
            let labelStart = offset
            append(label)
            inlines.append(inlineRange(itemPath, .listLabel, labelStart))
        }
        pendingLabels.removeAll()
        for (index, inline) in content.enumerated() {
            let inlinePath = path + [index]
            switch inline {
            case .text(let run):
                emitRun(run, inlinePath)
            case .link(let link):
                let slot = inlines.count
                let linkStart = offset
                inlines.append(inlineRange(inlinePath, .link, linkStart))
                for (runIndex, run) in link.runs.enumerated() { emitRun(run, inlinePath + [runIndex]) }
                inlines[slot].range = UTF16Range(location: linkStart, length: offset - linkStart)
            case .noteRef(let ref):
                let refStart = offset
                append(ref.label)
                inlines.append(inlineRange(inlinePath, .noteRef, refStart))
            case .hardBreak:
                let breakStart = offset
                append("\n")
                inlines.append(inlineRange(inlinePath, .hardBreak, breakStart))
            case .anchor(let id):
                _ = register(id)
                inlines.append(inlineRange(inlinePath, .anchor, offset))
            }
        }
        blocks.append(
            BlockRange(
                path: path, kind: kind, range: UTF16Range(location: start, length: offset - start), anchor: anchor))
        leafStarts.append(start)
        lastLeafEnd = offset
    }

    private mutating func emitRun(_ run: TextRun, _ path: NodePath) {
        let start = offset
        append(run.text)
        var range = inlineRange(path, .text, start)
        range.marks = run.marks
        inlines.append(range)
    }

    /// An inline range from `start` to the current offset.
    private func inlineRange(_ path: NodePath, _ kind: InlineKind, _ start: Int) -> InlineRange {
        InlineRange(path: path, kind: kind, range: UTF16Range(location: start, length: offset - start), marks: [])
    }
}

/// Number formatting of ordered list labels. Numbers a style cannot show use decimal.
enum ListNumbering {
    static func format(_ number: Int, _ style: ListStyle) -> String {
        switch style {
        case .decimal:
            return String(number)
        case .lowerAlpha, .upperAlpha:
            guard number >= 1 else { return String(number) }
            // Bijective base 26: a, b, ..., z, aa, ab, ...
            var n = number
            var letters: [Character] = []
            while n > 0 {
                n -= 1
                letters.append(Character(UnicodeScalar(UInt8(97 + n % 26))))
                n /= 26
            }
            let text = String(letters.reversed())
            return style == .upperAlpha ? text.uppercased() : text
        case .lowerRoman, .upperRoman:
            guard (1...3999).contains(number) else { return String(number) }
            var n = number
            var text = ""
            let table: [(Int, String)] = [
                (1000, "m"), (900, "cm"), (500, "d"), (400, "cd"), (100, "c"), (90, "xc"),
                (50, "l"), (40, "xl"), (10, "x"), (9, "ix"), (5, "v"), (4, "iv"), (1, "i"),
            ]
            for (value, symbol) in table {
                while n >= value {
                    text += symbol
                    n -= value
                }
            }
            return style == .upperRoman ? text.uppercased() : text
        }
    }
}
