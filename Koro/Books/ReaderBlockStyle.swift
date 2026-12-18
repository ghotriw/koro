import BookImport
import Foundation

/// How the reader presents one text block (a heading or a paragraph) of a book chapter. Derived from the chapter
/// document and its projection, never stored. It describes presentation only: the attributed string built from it
/// equals the projection's text exactly, so offsets, notes, highlighting and seeking are unaffected.
/// A Markdown entry has no styles and renders as before.
nonisolated struct ReaderBlockStyle: Equatable, Sendable {
    enum Role: Equatable, Sendable {
        case heading(level: Int)
        case paragraph
    }

    /// One enclosing container that indents the block, from the outermost inwards.
    enum Indent: Equatable, Sendable {
        case quote
        /// An unordered list item. Its marker carries no text, so only the indent shows it.
        case bullet
        /// An ordered list item and its generated label (`3. `, `c. `, `III. `) as the projection holds it.
        /// `startsHere` is true for the item's first text block, whose text begins with the label.
        case number(label: String, startsHere: Bool)
    }

    /// UTF-16 range of the block's text in the projection, without the separator before it.
    var range: NSRange
    var role: Role
    var indents: [Indent]
    /// The first or last block of an outermost quote or list: it keeps some space from what is around.
    var spaceBefore = false
    var spaceAfter = false

    var isQuoted: Bool { indents.contains(.quote) }
}

nonisolated extension ReaderBlockStyle {
    /// The styles of a chapter's main flow in reading order. `projection` must be the document's main-flow
    /// projection; a block it has no range for is skipped.
    static func make(document: ChapterDocument, projection: TextProjection) -> [ReaderBlockStyle] {
        var ranges: [NodePath: UTF16Range] = [:]
        for block in projection.blocks where block.kind == .heading || block.kind == .paragraph {
            ranges[block.path] = block.range
        }
        var labels: [NodePath: String] = [:]
        let text = projection.text as NSString
        for inline in projection.inlines where inline.kind == .listLabel {
            let range = inline.range.nsRange
            guard range.location >= 0, NSMaxRange(range) <= text.length else { continue }
            labels[inline.path] = text.substring(with: range)
        }
        var walker = Walker(ranges: ranges, labels: labels)
        walker.visit(document.blocks, parent: [], indents: [])
        return walker.styles
    }

    private struct Walker {
        let ranges: [NodePath: UTF16Range]
        let labels: [NodePath: String]
        var styles: [ReaderBlockStyle] = []

        mutating func visit(_ blocks: [Block], parent: NodePath, indents: [Indent]) {
            for (index, block) in blocks.enumerated() {
                let path = parent + [index]
                switch block.content {
                case .heading(let level, _):
                    leaf(.heading(level: min(max(level, 1), 6)), path, indents)
                case .paragraph:
                    leaf(.paragraph, path, indents)
                case .quotation(let children):
                    container(indents) { $0.visit(children, parent: path, indents: indents + [.quote]) }
                case .list(let list):
                    container(indents) { walker in
                        for (itemIndex, item) in list.items.enumerated() {
                            let itemPath = path + [itemIndex]
                            let before = walker.styles.count
                            let own: Indent =
                                list.ordered
                                ? .number(label: walker.labels[itemPath] ?? "", startsHere: false) : .bullet
                            walker.visit(item.blocks, parent: itemPath, indents: indents + [own])
                            // The label sits in the item's first text block.
                            if case .number(let label, _) = own, walker.styles.count > before {
                                walker.styles[before].indents[indents.count] = .number(label: label, startsHere: true)
                            }
                        }
                    }
                case .image, .sceneBreak:
                    break
                }
            }
        }

        private mutating func leaf(_ role: Role, _ path: NodePath, _ indents: [Indent]) {
            guard let range = ranges[path], range.length > 0 else { return }
            styles.append(ReaderBlockStyle(range: range.nsRange, role: role, indents: indents))
        }

        /// Marks the edges of an outermost container. Nested ones add no extra space.
        private mutating func container(_ indents: [Indent], _ body: (inout Walker) -> Void) {
            let before = styles.count
            body(&self)
            guard indents.isEmpty, styles.count > before else { return }
            styles[before].spaceBefore = true
            styles[styles.count - 1].spaceAfter = true
        }
    }
}

nonisolated extension Entry {
    /// Presentation of a document entry's blocks; empty for Markdown and for a document that cannot be read.
    /// Cached by document hash like the projection.
    var readerBlockStyles: [ReaderBlockStyle] {
        guard contentKind == .document, let hash = documentHash, let document = try? chapterDocument() else {
            return []
        }
        // The reader's cached projection: building another one would double the first opening of a long chapter.
        return ReaderBlockStyleCache.shared.styles(for: hash) {
            ReaderBlockStyle.make(document: document, projection: projection)
        }
    }
}

nonisolated final class ReaderBlockStyleCache: @unchecked Sendable {
    static let shared = ReaderBlockStyleCache()

    private let limit = 8
    private let lock = NSLock()
    private var styles: [String: [ReaderBlockStyle]] = [:]
    private var order: [String] = []

    func styles(for hash: String, build: () -> [ReaderBlockStyle]) -> [ReaderBlockStyle] {
        let key = "\(hash)#\(TextProjection.version)"
        lock.lock()
        if let cached = styles[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let built = build()
        lock.lock()
        defer { lock.unlock() }
        if styles[key] == nil {
            styles[key] = built
            order.append(key)
            while order.count > limit { styles[order.removeFirst()] = nil }
        }
        return built
    }
}
