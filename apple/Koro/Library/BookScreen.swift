import KoroBindings
import SwiftUI

/// A book: its cover, how much is read, "Resume", and its contents, or its chapters when it has none.
struct BookScreen: View {
    let id: String
    let open: (Route) -> Void

    @Environment(LibraryModel.self) private var library
    @Environment(WindowModel.self) private var window
    @State private var page: BookPage?
    @State private var actions = FolderActions()
    /// Under a reader it does not follow every place that is saved.
    @State private var isVisible = false

    /// Of the page, so that the title and the menu are of the same moment as the rest. Until it is read, or when it cannot be,
    /// the user can still see what it is and delete it.
    private var folder: Folder? { page?.folder ?? library.folder(id) }

    var body: some View {
        List {
            if let page {
                Section { header(page) }.koroRow()
                // Labels repeat, so a row is known by its place.
                Section { ForEach(Array(page.rows.enumerated()), id: \.offset) { row($0.element, chapters: page.chapters) } }.koroRow()
            }
        }
        .koroControls()
        .koroPage()
        .navigationTitle(folder?.name ?? "")
        .inlineTitle()
        .toolbar {
            if library.work != nil {
                ToolbarItem(placement: .primaryAction) { Button("Audio", systemImage: "waveform") { open(.audio(id)) } }
            }
            ToolbarItem(placement: .primaryAction) {
                if let folder {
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
        await library.attempt(in: window) {
            // The window leaves a book that was deleted; after an error it shows what it had.
            if let found = try await library.find({ [id] in try $0.book(id: id) }) { page = found }
        }
    }

    private func header(_ page: BookPage) -> some View {
        let folder = page.folder
        return VStack(spacing: 12) {
            Cover(title: folder.name, path: folder.cover, symbol: folder.symbol, size: 160)
            Text(folder.name).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
            if !folder.authors.isEmpty {
                Text(folder.authors).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            ProgressView(value: page.progress)
            Text("\(page.progress, format: .percent.precision(.fractionLength(0))) read")
                .font(.caption).foregroundStyle(.secondary)
            if let resumed = page.resumed.map({ page.chapters[Int($0)] }) {
                Button {
                    open(.reader(Opening(id: id, isBook: true, initialTitle: resumed.title)))
                } label: {
                    VStack(spacing: 2) {
                        Text(folder.readingPlace == nil ? "Read" : "Resume").font(.headline)
                        Text(resumed.title).font(.caption).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                #if os(iOS)
                    .tint(Color(uiColor: KoroTheme.buttonFill))
                    .foregroundStyle(.white)
                #endif
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    @ViewBuilder private func row(_ row: BookRow, chapters: [Entry]) -> some View {
        let label = Text(row.label.isEmpty ? "Untitled" : row.label).padding(.leading, CGFloat(row.depth) * 16)
        if let entry = row.chapter.map({ chapters[Int($0)] }) {
            Button {
                // Where the item leads, whatever place the chapter had. An auxiliary chapter opens on its own.
                let place = row.anchor.map { Opening.Place.section(entry: entry.id, anchor: $0) } ?? .chapter(entry.id)
                open(.reader(.entry(entry, at: place)))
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
