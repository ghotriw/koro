import KoroBindings
import SwiftUI

/// A book: its cover, how much is read, "Resume", and its contents, or its chapters when it has none.
struct BookScreen: View {
    let id: String
    let open: (Route) -> Void

    @Environment(LibraryModel.self) private var library
    @Environment(WindowModel.self) private var window
    @State private var shown: Shown?
    @State private var actions = FolderActions()
    /// Under a reader it does not follow every place that is saved.
    @State private var isVisible = false

    private struct Shown {
        var chapters: [String: Entry]
        var rows: [Row]
        var progress: Double
        /// The chapter the book is resumed in.
        var resumed: Entry?
    }

    private nonisolated struct Row: Identifiable, Sendable {
        /// Labels repeat, so a row is known by its place.
        let id: Int
        let label: String
        /// None for a group.
        let entry: String?
        /// The place in the chapter the item names; none for its start.
        var anchor: String?
        let depth: Int
    }

    var body: some View {
        List {
            if let folder = library.folder(id), let shown {
                Section { header(folder, shown) }
                Section { ForEach(shown.rows) { row($0, chapters: shown.chapters) } }
            }
        }
        .navigationTitle(library.folder(id)?.name ?? "")
        .inlineTitle()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if let folder = library.folder(id) {
                    Menu("More", systemImage: "ellipsis") { FolderMenu(folder: folder, actions: actions) }
                }
            }
        }
        .folderActions(actions)
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
        .task(id: isVisible ? library.revision : nil) { if isVisible { await load() } }
    }

    private func load() async {
        var loaded: (Folder, [Entry], [ContentsItem], Double)?
        await library.attempt(in: window) {
            loaded = try await library.find { [id] core in
                (try core.folder(id: id), try core.entries(folder: id), try core.contents(book: id), try core.bookProgress(id: id))
            }
        }
        // The window leaves a book that was deleted; after an error it shows what it had.
        guard let (folder, entries, contents, progress) = loaded else { return }
        let chapters = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        var rows = Self.rows(contents, known: Set(chapters.keys))
        if !rows.contains(where: { $0.entry != nil }) {
            rows = entries.enumerated().map { Row(id: $0, label: $1.title, entry: $1.id, depth: 0) }
        }
        let place = folder.readingPlace.flatMap { chapters[$0.entry] }
        shown = Shown(
            chapters: chapters, rows: rows, progress: progress, resumed: place ?? entries.first { $0.isPrimary })
    }

    /// The contents as rows. An item that leads nowhere stays only above items that lead somewhere.
    private static func rows(_ contents: [ContentsItem], known: Set<String>) -> [Row] {
        var rows: [Row] = []
        func add(_ items: [ContentsItem], depth: Int) {
            for item in items {
                let entry = item.entry.flatMap { known.contains($0) ? $0 : nil }
                let index = rows.count
                rows.append(Row(id: index, label: item.label.isEmpty ? "Untitled" : item.label, entry: entry, anchor: item.anchor, depth: depth))
                add(item.children, depth: depth + 1)
                if entry == nil, !rows[index...].contains(where: { $0.entry != nil }) { rows.removeSubrange(index...) }
            }
        }
        add(contents, depth: 0)
        return rows
    }

    private func header(_ folder: Folder, _ shown: Shown) -> some View {
        VStack(spacing: 12) {
            Cover(title: folder.name, path: folder.cover, symbol: folder.symbol, size: 160)
            Text(folder.name).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
            if !folder.authors.isEmpty {
                Text(folder.authors).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            ProgressView(value: shown.progress)
            Text("\(shown.progress, format: .percent.precision(.fractionLength(0))) read")
                .font(.caption).foregroundStyle(.secondary)
            if let resumed = shown.resumed {
                Button {
                    open(.reader(Opening(id: id, isBook: true)))
                } label: {
                    VStack(spacing: 2) {
                        Text(folder.readingPlace == nil ? "Read" : "Resume").font(.headline)
                        Text(resumed.title).font(.caption).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    @ViewBuilder private func row(_ row: Row, chapters: [String: Entry]) -> some View {
        let label = Text(row.label).padding(.leading, CGFloat(row.depth) * 16)
        if let entry = row.entry.flatMap({ chapters[$0] }) {
            Button {
                // Where the item leads, whatever place the chapter had. An auxiliary chapter opens on its own.
                let place = row.anchor.map { Opening.Place.section(entry: entry.id, anchor: $0) } ?? .chapter(entry.id)
                open(.reader(.entry(entry, in: library.folder(id), at: place)))
            } label: {
                HStack {
                    label
                    Spacer(minLength: 0)
                    if entry.finishedAt != nil { FinishedMark() }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .contextMenu { FinishedButton(entry: entry) }
        } else {
            label.font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
        }
    }
}
