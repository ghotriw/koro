import CryptoKit
import Foundation

extension BookDocument {
    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// A target of a link or note reference, for walking a document without caring which it is.
enum AnyTarget {
    case anchor(AnchorID)
    case entry(ChapterID, AnchorID?)
    case qualified(ChapterID, AnchorID)
    case local(String)
    case external(String)
}

extension ChapterDocument {
    /// The anchors of the main flow: block, list item and inline anchors.
    func mainFlowAnchors() -> Set<AnchorID> {
        var result: Set<AnchorID> = []
        walkAnchors(blocks) { result.insert($0) }
        return result
    }

    func forEachTarget(_ body: (AnyTarget) -> Void) {
        func visit(_ blocks: [Block]) {
            for block in blocks {
                switch block.content {
                case .heading(_, let inlines), .paragraph(let inlines):
                    for inline in inlines {
                        switch inline {
                        case .link(let link):
                            switch link.target {
                            case .anchor(let id): body(.anchor(id))
                            case .entry(let id, let anchor): body(.entry(id, anchor))
                            case .external(let url): body(.external(url))
                            }
                        case .noteRef(let ref):
                            switch ref.target {
                            case .local(let id): body(.local(id))
                            case .qualified(let entry, let anchor): body(.qualified(entry, anchor))
                            }
                        default: break
                        }
                    }
                case .quotation(let inner): visit(inner)
                case .list(let list): for item in list.items { visit(item.blocks) }
                case .image, .sceneBreak: break
                }
            }
        }
        visit(blocks)
        for id in notes.keys.sorted() { visit(notes[id] ?? []) }
    }
}

private func walkAnchors(_ blocks: [Block], _ body: (AnchorID) -> Void) {
    for block in blocks {
        if let anchor = block.anchor { body(anchor) }
        switch block.content {
        case .heading(_, let inlines), .paragraph(let inlines):
            for case .anchor(let id) in inlines { body(id) }
        case .quotation(let inner): walkAnchors(inner, body)
        case .list(let list):
            for item in list.items {
                if let anchor = item.anchor { body(anchor) }
                walkAnchors(item.blocks, body)
            }
        case .image, .sceneBreak: break
        }
    }
}

extension ChapterDocument {
    /// Rebuilds the document with every text block's inlines replaced. Used to resolve provisional link targets.
    func mapInlines(_ transform: ([Inline]) -> [Inline]) -> ChapterDocument {
        func map(_ blocks: [Block]) -> [Block] {
            blocks.map { block in
                var block = block
                switch block.content {
                case .heading(let level, let inlines):
                    block.content = .heading(level: level, inlines: transform(inlines))
                case .paragraph(let inlines): block.content = .paragraph(inlines: transform(inlines))
                case .quotation(let inner): block.content = .quotation(blocks: map(inner))
                case .list(var list):
                    list.items = list.items.map { item in
                        var item = item
                        item.blocks = map(item.blocks)
                        return item
                    }
                    block.content = .list(list)
                case .image, .sceneBreak: break
                }
                return block
            }
        }
        var copy = self
        copy.blocks = map(blocks)
        copy.notes = notes.mapValues(map)
        return copy
    }
}

extension ChapterDocument {
    /// The same document with every chapter ID in a link, note reference or contents of other chapters replaced by
    /// `map[id]`. An ID the map lacks stays as it is. The app uses it to turn the importer's temporary chapter IDs
    /// into entry IDs.
    public func replacingChapterIDs(_ map: [ChapterID: String]) -> ChapterDocument {
        mapInlines { inlines in
            inlines.map { inline in
                switch inline {
                case .link(var link):
                    if case .entry(let id, let anchor) = link.target {
                        link.target = .entry(map[id] ?? id, anchor: anchor)
                    }
                    return .link(link)
                case .noteRef(var ref):
                    if case .qualified(let id, let anchor) = ref.target {
                        ref.target = .qualified(entry: map[id] ?? id, anchor: anchor)
                    }
                    return .noteRef(ref)
                default: return inline
                }
            }
        }
    }

    /// The note reference at a main-flow inline path of the projection (`InlineRange.path`), or nil when the path
    /// does not lead to one.
    public func noteRef(at path: NodePath) -> NoteRef? {
        func find(_ blocks: [Block], _ path: ArraySlice<Int>) -> NoteRef? {
            guard let first = path.first, blocks.indices.contains(first) else { return nil }
            let rest = path.dropFirst()
            switch blocks[first].content {
            case .heading(_, let inlines), .paragraph(let inlines):
                guard rest.count == 1, let index = rest.first, inlines.indices.contains(index),
                    case .noteRef(let ref) = inlines[index]
                else { return nil }
                return ref
            case .quotation(let children):
                return find(children, rest)
            case .list(let list):
                guard let item = rest.first, list.items.indices.contains(item) else { return nil }
                return find(list.items[item].blocks, rest.dropFirst())
            case .image, .sceneBreak:
                return nil
            }
        }
        return find(blocks, path[...])
    }
}
