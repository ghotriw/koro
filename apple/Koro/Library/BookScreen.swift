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
            HStack(spacing: 16) {
                Cover(title: folder.name, path: folder.cover, symbol: folder.symbol, size: 112, height: 168)
                VStack(alignment: .leading, spacing: 8) {
                    Text(folder.name).font(.title3.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                    if !folder.authors.isEmpty {
                        Text(folder.authors).font(.subheadline).foregroundStyle(.secondary)
                    }
                    if let description = folder.description, !description.isEmpty {
                        BookDescription(text: description)
                    }
                    ProgressView(value: page.progress).padding(.top, 4)
                    Text("\(page.progress, format: .percent.precision(.fractionLength(0))) read")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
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
                .tint(Color(KoroTheme.buttonFill))
                .foregroundStyle(.white)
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

private struct BookDescription: View {
    let text: String
    @State private var showsDescription = false
    @State private var fullHeight: CGFloat = 0
    @State private var previewHeight: CGFloat = 0

    var body: some View {
        let label = Text(text).font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
        let preview = label.lineLimit(3).fixedSize(horizontal: false, vertical: true)
        Group {
            if fullHeight > previewHeight {
                Button { showsDescription = true } label: { preview.contentShape(.rect) }
                    .buttonStyle(.plain)
                    .accessibilityHint("Show full description")
                    .accessibilityIdentifier("book-description")
            } else {
                preview
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { previewHeight = $0 }
        .background {
            label.fixedSize(horizontal: false, vertical: true)
                .hidden()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
        }
        .sheet(isPresented: $showsDescription) {
            NavigationStack {
                ScrollView {
                    Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding()
                }
                .editorSize(width: 480, height: 360)
                .navigationTitle("Description")
                .inlineTitle()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { showsDescription = false } }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }
}
