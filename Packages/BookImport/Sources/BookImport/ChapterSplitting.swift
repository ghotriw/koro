extension ConvertedChapter {
    /// The document cut into chapters where two or more contents items lead to different blocks of it. Under an item
    /// that leads into the document, nested items are sections and cut nothing; an item without a place here (a group
    /// without a link, a missing fragment, a link to another file) leaves the cuts to its children. Text before the
    /// first cut becomes a chapter of its own. The first part keeps the ID.
    func split(by contents: [RawContentsItem]) -> [ConvertedChapter] {
        let locations = Dictionary(fragments.map { ($0.fragment, $0.location) }) { first, _ in first }
        var blockOfAnchor: [AnchorID: Int] = [:]
        for (index, block) in document.blocks.enumerated() {
            for anchor in ChapterDocument(blocks: [block]).mainFlowAnchors() { blockOfAnchor[anchor] = index }
        }

        /// The block a contents item leads to, if it leads into the main flow of this document.
        func block(of item: RawContentsItem) -> Int? {
            guard item.path == path else { return nil }
            guard let fragment = item.fragment, !fragment.isEmpty else { return 0 }
            switch locations[fragment] {
            case .start?: return 0
            case .anchor(let id)?: return blockOfAnchor[id]
            case .note?, nil: return nil
            }
        }
        var cuts: Set<Int> = []
        func walk(_ items: [RawContentsItem]) {
            for item in items {
                if let block = block(of: item) { cuts.insert(block) } else { walk(item.children) }
            }
        }
        walk(contents)
        guard cuts.count > 1 else { return [self] }

        let starts = cuts.union([0]).sorted()
        var parts = zip(starts, starts.dropFirst() + [document.blocks.count]).enumerated().map { index, range in
            var part = self
            part.document.blocks = Array(document.blocks[range.0..<range.1])
            part.document.notes = notes(referencedFrom: part.document.blocks)
            part.fragments = []
            if index > 0 {
                part.id = "\(id)-\(index + 1)"
                part.splitFrom = id
            }
            return part
        }
        // Notes that only other unreferenced notes name have no part of their own; they are kept with the first,
        // together with the notes they reference, even when another part holds those too.
        let kept = Set(parts.flatMap(\.document.notes.keys))
        for (id, note) in document.notes where !kept.contains(id) {
            parts[0].document.notes[id] = note
            parts[0].document.notes.merge(notes(referencedFrom: note)) { first, _ in first }
        }

        // A note that several parts reference is copied to each; its fragments lead to the first.
        var partOfNote: [String: Int] = [:]
        var partOfAnchor = blockOfAnchor.mapValues { block in (starts.lastIndex { $0 <= block }) ?? 0 }
        for (index, part) in parts.enumerated() {
            for (id, note) in part.document.notes where partOfNote[id] == nil {
                partOfNote[id] = index
                for anchor in ChapterDocument(blocks: note).mainFlowAnchors() { partOfAnchor[anchor] = index }
            }
        }
        for entry in fragments {
            let part: Int?
            switch entry.location {
            case .start: part = 0
            case .anchor(let id): part = partOfAnchor[id]
            case .note(let id): part = partOfNote[id]
            }
            parts[part ?? 0].fragments.append(entry)
        }
        return parts
    }

    /// The detached notes that the blocks reference, directly or from inside another note.
    private func notes(referencedFrom blocks: [Block]) -> [String: [Block]] {
        var result: [String: [Block]] = [:]
        var waiting = [blocks]
        while let next = waiting.popLast() {
            ChapterDocument(blocks: next).forEachTarget { target in
                guard case .local(let id) = target, result[id] == nil, let note = document.notes[id] else { return }
                result[id] = note
                waiting.append(note)
            }
        }
        return result
    }
}
