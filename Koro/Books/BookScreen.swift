import BookImport
import Foundation

/// What the book screen decides without a view: where "Resume" opens, how far the book is read, and which contents
/// targets can be followed. Pure functions of values, so none of it needs a store.

// MARK: - Progress

/// How much of one chapter is read, and what the chapter weighs.
nonisolated struct ChapterProgress: Equatable {
    /// `Entry.renderedTextLength`; a chapter whose length is unknown weighs nothing.
    var length: Int?
    /// 0 to 1.
    var fraction: Double
}

nonisolated enum ReadProgress {
    /// The share of the book that is read, weighted by each chapter's rendered text length: a long chapter counts
    /// for more than a short one. Auxiliary chapters count like the others.
    static func weighted(_ chapters: [ChapterProgress]) -> Double {
        let total = chapters.reduce(0) { $0 + max($1.length ?? 0, 0) }
        guard total > 0 else { return 0 }
        let read = chapters.reduce(0.0) { $0 + Double(max($1.length ?? 0, 0)) * min(max($1.fraction, 0), 1) }
        return min(read / Double(total), 1)
    }
}

nonisolated extension Entry {
    /// How far the chapter is read: finished counts as all of it; otherwise the saved place in its text, when it was
    /// made in the text as it is now. Nothing loads the chapter: the place and its length are on the entry.
    var readFraction: Double {
        if finishedAt != nil { return 1 }
        guard let length = renderedTextLength, length > 0, let place = readingPlace else { return 0 }
        return min(Double(max(place, 0)) / Double(length), 1)
    }

    var chapterProgress: ChapterProgress {
        ChapterProgress(length: renderedTextLength, fraction: readFraction)
    }
}

nonisolated extension Folder {
    /// The book's progress, from the chapters' own fields only.
    var bookProgress: Double { ReadProgress.weighted(entries.map(\.chapterProgress)) }

    /// The chapter "Resume" opens: the one the user last played or read, or the first chapter when none is
    /// recorded or the recorded one is gone. Its own saved position is applied when it opens. An auxiliary chapter
    /// is never one: it opens in a sheet and holds no place.
    var resumeEntry: Entry? {
        if let id = lastEntryID, let entry = entries.first(where: { $0.id == id && $0.isPrimary }) { return entry }
        return entries.inLibraryOrder().first { $0.isPrimary }
    }

    /// Turning a folder into a book and back changes only the kind (decisions 9 and 10 of docs/books-library.md):
    /// the manifest, protection, read-only chapters and `continuousPlayback` stay as they are.
    func convert(to newKind: FolderKind) {
        guard kind != newKind else { return }
        kind = newKind
    }
}

// MARK: - Contents

/// A contents item the book screen can show: its label, where it leads when it leads anywhere, and its children.
nonisolated struct ContentsNode: Identifiable, Equatable {
    /// The item's place in the tree, so a label that repeats stays distinct.
    var id: String
    var label: String
    var entryID: UUID?
    var anchor: String?
    var children: [ContentsNode]

    /// The nodes of a tree that lead somewhere, in order, children after their parent.
    var targets: [ContentsNode] {
        (entryID == nil ? [] : [self]) + children.flatMap(\.targets)
    }
}

nonisolated enum BookContents {
    /// The contents tree as the book screen shows it.
    /// - A target on a chapter that is not in the book is dropped: its item stays only to hold children that lead
    ///   somewhere.
    /// - An item with no target and no children left is dropped.
    /// - Nil when no target is left, so the screen shows the chapter list instead.
    static func nodes(_ items: [BookContentsItem], chapters: Set<UUID>) -> [ContentsNode]? {
        let nodes = resolve(items, chapters: chapters, prefix: "")
        return nodes.contains { !$0.targets.isEmpty } ? nodes : nil
    }

    private static func resolve(_ items: [BookContentsItem], chapters: Set<UUID>, prefix: String) -> [ContentsNode] {
        var nodes: [ContentsNode] = []
        for (index, item) in items.enumerated() {
            let id = "\(prefix)/\(index)"
            let children = resolve(item.children, chapters: chapters, prefix: id)
            let reachable = item.entryID.flatMap { chapters.contains($0) ? $0 : nil }
            guard reachable != nil || !children.isEmpty else { continue }
            nodes.append(
                ContentsNode(
                    id: id, label: item.label, entryID: reachable, anchor: reachable == nil ? nil : item.anchor,
                    children: children))
        }
        return nodes
    }

    /// Decodes a manifest's contents; nothing when there are none or they cannot be read.
    static func items(in manifest: BookManifest?) -> [BookContentsItem] {
        guard let data = manifest?.contents else { return [] }
        return (try? JSONDecoder().decode([BookContentsItem].self, from: data)) ?? []
    }

    /// Where the chapter opens for a target: the anchor's place in the chapter's projection, or the start of the
    /// chapter when the target has no anchor or the projection no longer knows it.
    static func offset(of anchor: String?, in projection: TextProjection) -> Int? {
        guard let anchor, let offset = projection.anchors[anchor], offset > 0 else { return nil }
        return min(offset, projection.text.utf16.count)
    }

    /// The range the reader opens at for `offset`: the word's first character, nothing for the chapter start.
    static func openingRange(at offset: Int?, in projection: TextProjection) -> NSRange? {
        guard let offset else { return nil }
        let length = projection.text.utf16.count
        guard offset < length else { return nil }
        return NSRange(location: offset, length: 1)
    }
}
