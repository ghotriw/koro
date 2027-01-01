import KoroBindings
import SwiftUI
import UniformTypeIdentifiers

enum DisplayMode: String { case grid, list }

/// A folder with the folders, books and entries in it, or the top of the library.
struct FolderScreen: View {
    @State private var showsSettings = false
    let id: String?
    let open: (Route) -> Void

    @Environment(LibraryModel.self) private var library
    @Environment(WindowModel.self) private var window
    @AppStorage("displayMode") private var mode = DisplayMode.grid
    @State private var entries: [Entry] = []
    @State private var actions = FolderActions()
    @State private var edited: EntryEditor.Subject?
    @State private var moved: Entry?
    @State private var deleted: Entry?
    /// What the file importer is open for. A view shows only one, so both kinds share it.
    @State private var isImportingBook = true
    @State private var isChoosingFile = false

    private var folder: Folder? { library.folder(id) }
    private var inside: [Folder] { library.folders(in: id) }

    var body: some View {
        Group {
            if mode == .grid { grid } else { list }
        }
        .navigationTitle(id == nil ? "Library" : folder?.name ?? "")
        .toolbar { toolbar }
        .overlay {
            if let failure = library.failure {
                ContentUnavailableView {
                    Label("The Library Cannot Be Read", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Try Again") { Task { await library.refresh() } }.koroActionText()
                }
            } else if library.isLoaded, inside.isEmpty, entries.isEmpty {
                ContentUnavailableView(
                    "Nothing Here Yet", systemImage: "books.vertical",
                    description: Text(id == nil ? "Import a book or make a folder." : "Add an entry, a folder or a book."))
            }
        }
        .onAppear { library.showsList(true) }
        .onDisappear { library.showsList(false) }
        .task(id: library.entryRevision) {
            guard let id else { return }
            await library.attempt(in: window) {
                // The window leaves a folder that was deleted.
                if let found = try await library.find({ try $0.entries(folder: id) }) { entries = found }
            }
        }
        .folderActions(actions, parent: id)
        .fileImporter(
            isPresented: $isChoosingFile, allowedContentTypes: isImportingBook ? [.epub] : [.plainText, .markdown],
            allowsMultipleSelection: !isImportingBook
        ) { result in
            switch result {
            case .success(let files): add(files)
            case .failure(let error): library.show(error.localizedDescription, in: window)
            }
        }
        .dropDestination(for: URL.self) { files, _ in
            add(files)
            return !files.isEmpty
        }
        .sheet(item: $edited) { EntryEditor(subject: $0) }
        .sheet(item: $moved) { MoveSheet(item: .entry($0)) }
        .alert(
            "Delete “\(deleted?.title ?? "")”?", isPresented: .isSet($deleted),
            presenting: deleted
        ) { entry in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { library.change(in: window) { try $0.deleteEntry(id: entry.id) } }
        } message: { _ in
            Text("Its notes go with it. This cannot be undone.")
        }
    }

    private func add(_ files: [URL]) {
        let (books, others) = (files.filter { $0.pathExtension.lowercased() == "epub" }, files)
        if let book = books.first {
            library.importBook(book, into: id, in: window)
            if files.count > 1 { library.show("One book is imported at a time. The other files were not added.", in: window) }
        } else if let id {
            library.addTextFiles(others, to: id, in: window)
        } else if !others.isEmpty {
            library.show("Texts go into a folder. Open one, or make a new one, and add them there.", in: window)
        }
    }

    // MARK: - Lists

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 200), spacing: 20)], spacing: 25) {
                ForEach(inside) { folder in
                    Tile(title: folder.name, path: folder.cover, symbol: folder.symbol) { open(.folder(folder.id)) }
                        .overlay(alignment: .topTrailing) { if folder.kind != .book { CountBadge(folder.itemCount) } }
                        .contextMenu { FolderMenu(folder: folder, actions: actions) }
                }
                ForEach(entries) { entry in
                    Tile(title: entry.title, symbol: "doc.text") { open(entry) }
                        .overlay(alignment: .topTrailing) { if entry.finishedAt != nil { FinishedMark().padding(8) } }
                        .contextMenu { menu(for: entry) }
                }
            }
            .padding()
        }
        .koroControls()
        .koroPage()
    }

    private var list: some View {
        List {
            if !inside.isEmpty {
                Section {
                    ForEach(inside) { folder in
                        Button { open(.folder(folder.id)) } label: { FolderRow(folder: folder, detail: folder.summary) }
                            .buttonStyle(.plain)
                            .contextMenu { FolderMenu(folder: folder, actions: actions) }
                            // A destructive swipe removes the row before the user confirms.
                            .swipeActions {
                                Button("Delete", systemImage: "trash") { actions.deleted = folder }.tint(.red)
                                Button("Edit", systemImage: "pencil") { actions.edited = folder }.tint(.orange)
                                Button("Move", systemImage: "folder") { actions.moved = folder }.tint(.indigo)
                            }
                    }
                }
                .koroRow()
            }
            Section {
                ForEach(entries) { entry in
                    Button { open(entry) } label: { row(for: entry) }
                        .buttonStyle(.plain)
                        .contextMenu { menu(for: entry) }
                        .swipeActions {
                            Button("Delete", systemImage: "trash") { deleted = entry }.tint(.red)
                            Button("Edit", systemImage: "pencil") { edit(entry) }.tint(.orange)
                            Button("Move", systemImage: "folder") { moved = entry }.tint(.indigo)
                        }
                }
                .onMove(perform: reorder)
                .koroRow()
            }
        }
        .koroControls()
        .koroPage()
    }

    private func row(for entry: Entry) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(entry.title).font(.headline)
                Text(entry.created, style: .date).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if entry.finishedAt != nil { FinishedMark() }
        }
        .contentShape(.rect)
    }

    @ViewBuilder private func menu(for entry: Entry) -> some View {
        FinishedButton(entry: entry)
        Button("Copy Text", systemImage: "doc.on.doc") {
            Task {
                await library.attempt(in: window) {
                    let now = try await library.ask { try $0.entryForEditing(id: entry.id) }
                    Clipboard.copy("\(now.title)\n\n\(now.markdown)")
                }
            }
        }
        Button("Edit", systemImage: "pencil") { edit(entry) }
        Button("Move to…", systemImage: "folder") { moved = entry }
        Divider()
        Button("Delete", systemImage: "trash", role: .destructive) { deleted = entry }
    }

    private func open(_ entry: Entry) { open(.reader(.entry(entry))) }

    private func edit(_ entry: Entry) {
        Task {
            await library.attempt(in: window) {
                let now = try await library.ask { try $0.entryForEditing(id: entry.id) }
                edited = .entry(entry, now)
            }
        }
    }

    private func reorder(from source: IndexSet, to destination: Int) {
        guard let id else { return }
        // Shown at once; the core says the same a moment later.
        entries.move(fromOffsets: source, toOffset: destination)
        let order = entries.map(\.id)
        library.change(in: window) { try $0.orderEntries(folder: id, order: order) }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if id == nil {
                Button("Notes", systemImage: "note.text") { open(.notes) }
                if let models = library.models {
                    #if os(macOS)
                        SettingsLink { Label("Settings", systemImage: "gearshape") }
                    #else
                        Button("Settings", systemImage: "gearshape") { showsSettings = true }
                            .sheet(isPresented: $showsSettings) { SettingsSheet(models: models, player: library.player, sync: library.sync) }
                    #endif
                }
            }
            Picker("View", selection: $mode) {
                Label("Grid", systemImage: "square.grid.2x2").tag(DisplayMode.grid)
                Label("List", systemImage: "list.bullet").tag(DisplayMode.list)
            }
            .pickerStyle(.menu)
            Menu("Add", systemImage: "plus") {
                if let id {
                    Button("New Entry", systemImage: "doc.badge.plus") { edited = .new(folder: id) }
                    Button("Add Text Files…", systemImage: "doc.text") { chooseFile(isBook: false) }
                }
                Button("New Folder", systemImage: "folder.badge.plus") { actions.isAdding = true }
                Button("Import Book (EPUB)…", systemImage: "book.closed") { chooseFile(isBook: true) }
                    .disabled(library.importing != nil)
            }
        }
    }

    private func chooseFile(isBook: Bool) {
        isImportingBook = isBook
        isChoosingFile = true
    }
}

// MARK: - Parts

private struct Tile: View {
    let title: String
    var path: String?
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                Cover(title: title, path: path, symbol: symbol, size: 150)
                    .shadow(color: .black.opacity(0.1), radius: 10, y: 5)
                Text(title).font(.subheadline.weight(.medium)).lineLimit(2).multilineTextAlignment(.leading)
            }
            .frame(maxWidth: 150, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

private struct CountBadge: View {
    let count: UInt32
    init(_ count: UInt32) { self.count = count }

    var body: some View {
        if count > 0 {
            Text("\(count)")
                .font(.caption2.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.black.opacity(0.35), in: .capsule)
                .padding(8)
                .accessibilityLabel("\(count) items")
        }
    }
}

struct FinishedMark: View {
    var body: some View {
        Image(systemName: "checkmark.circle.fill")
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, .green)
            .accessibilityLabel("Finished")
    }
}

struct FinishedButton: View {
    let entry: Entry
    @Environment(LibraryModel.self) private var library
    @Environment(WindowModel.self) private var window

    var body: some View {
        if entry.finishedAt == nil {
            Button("Mark as Finished", systemImage: "checkmark.circle") { set(true) }
        } else {
            Button("Mark as Unfinished", systemImage: "arrow.uturn.backward.circle") { set(false) }
        }
    }

    private func set(_ isFinished: Bool) {
        library.change(in: window) { [id = entry.id] in try $0.setFinished(id: id, isFinished: isFinished) }
    }
}

/// A folder's small cover, its name and a line about it.
struct FolderRow: View {
    let folder: Folder
    var detail: String?

    var body: some View {
        HStack(spacing: 12) {
            Cover(title: folder.name, path: folder.cover, symbol: folder.symbol, size: 36)
            VStack(alignment: .leading) {
                Text(folder.name).font(.headline)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
        }
        .contentShape(.rect)
    }
}

extension Folder {
    var symbol: String { kind == .book ? "book.fill" : icon }

    /// What a list says about it.
    var summary: String {
        if kind == .book { return authors }
        return "\(itemCount) \(itemCount == 1 ? "item" : "items")"
    }

    var authors: String { credits.filter { $0.role == "author" }.map(\.name).joined(separator: ", ") }
}
