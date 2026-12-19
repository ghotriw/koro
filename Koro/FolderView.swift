import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import ZIPFoundation

struct FolderView: View {
    @Environment(\.modelContext) private var modelContext
    let folder: Folder

    @AppStorage("entryDisplayMode") private var displayMode: DisplayMode = .grid

    @State private var showingAddEntrySheet = false
    /// The book's audio screen, opened from the toolbar.
    @State private var showingBookAudio = false
    /// The book screen's first appearance has been timed; later ones and re-evaluations of the body are not.
    @State private var openMeasured = false
    @State private var entryToEdit: Entry?
    @State private var entryToOpen: Entry?
    /// A chapter opened from the book screen, at a contents target's place.
    @State private var chapterToOpen: ChapterOpening?
    /// An auxiliary chapter of a book, shown in a read-only sheet.
    @State private var auxiliaryToShow: Entry?
    @State private var entryToDelete: Entry?
    @State private var showingDeleteConfirmation = false

    @State private var showingImporter = false
    @State private var importError: String?
    @State private var isImporting = false

    var sortedEntries: [Entry] {
        folder.entries.inLibraryOrder()
    }

    private func markUnfinished(_ entry: Entry) {
        entry.markUnfinished()
        try? modelContext.save()
    }

    @ViewBuilder private func unfinishedAction(for entry: Entry) -> some View {
        if entry.finishedAt != nil {
            Button {
                markUnfinished(entry)
            } label: {
                Label("Mark as Unfinished", systemImage: "arrow.uturn.backward.circle")
            }
        }
    }

    let columns = [
        GridItem(.adaptive(minimum: 150, maximum: 200), spacing: 20)
    ]

    var body: some View {
        Group {
            if folder.kind == .book {
                bookView
            } else if displayMode == .grid {
                gridView
            } else {
                listView
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            MiniPlayer(shownEntryID: nil) { entryToOpen = $0 }
        }
        .navigationTitle(folder.name)
        .navigationDestination(item: $entryToOpen) { entry in
            ReaderView(entry: entry)
        }
        .navigationDestination(isPresented: $showingBookAudio) { BookAudioView(folder: folder) }
        .navigationDestination(item: $chapterToOpen) { opening in
            ReaderView(entry: opening.entry, startRange: opening.range, bookEntry: opening.bookEntry)
        }
        .sheet(item: $auxiliaryToShow) { AuxiliaryChapterSheet(entry: $0) }
        .alert("Delete Entry", isPresented: $showingDeleteConfirmation, presenting: entryToDelete) { entry in
            Button("Delete", role: .destructive) {
                deleteEntry(entry)
            }
            Button("Cancel", role: .cancel) {
                entryToDelete = nil
            }
        } message: { entry in
            Text("Are you sure you want to delete '\(entry.title)'? This action cannot be undone.")
        }
        .toolbar {
            if folder.kind == .book {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingBookAudio = true
                    } label: {
                        Label("Audio", systemImage: "waveform")
                    }
                }
            }
            // An imported book keeps its chapters as they are: nothing to add, reorder or remove.
            if !folder.protectsStructure {
                #if os(iOS)
                    ToolbarItem(placement: .navigationBarLeading) {
                        EditButton()
                    }
                #endif

                ToolbarItemGroup(placement: .primaryAction) {
                    Button(action: { showingImporter = true }) {
                        if isImporting {
                            ProgressView()
                        } else {
                            Label("Import ZIP", systemImage: "square.and.arrow.down")
                        }
                    }
                    .disabled(isImporting)

                    Button {
                        showingAddEntrySheet = true
                    } label: {
                        Label("Add", systemImage: "plus")
                    }
                }
            }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.zip], allowsMultipleSelection: false) {
            result in
            switch result {
            case .success(let urls):
                guard let selectedURL = urls.first else { return }
                importZip(from: selectedURL)
            case .failure(let error):
                importError = error.localizedDescription
            }
        }
        .alert("Import Error", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } }))
        {
            Button("OK", role: .cancel) {}
        } message: {
            if let error = importError {
                Text(error)
            }
        }
        .sheet(isPresented: $showingAddEntrySheet) {
            NavigationStack {
                BookCreationView(folder: folder) { entry in
                    entryToOpen = entry
                }
            }
        }
        .sheet(item: $entryToEdit) { entry in
            NavigationStack {
                EntryEditView(entry: entry)
            }
        }
        .overlay {
            if folder.entries.isEmpty && !folder.protectsStructure {
                ContentUnavailableView(
                    "No Entries", systemImage: "doc.badge.plus",
                    description: Text("Tap the + button to create a new entry."))
            }
        }
    }

    private var gridView: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 25) {
                ForEach(sortedEntries) { entry in
                    NavigationLink {
                        ReaderView(entry: entry)
                    } label: {
                        CoverView(
                            title: entry.title,
                            size: 160,
                            isFolder: false
                        )
                        .overlay(alignment: .topTrailing) {
                            if entry.finishedAt != nil {
                                Image(systemName: "checkmark.circle.fill")
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .green)
                                    .font(.title3)
                                    .padding(6)
                                    .accessibilityLabel("Finished")
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        unfinishedAction(for: entry)

                        if !entry.isReadOnly {
                            Button {
                                Clipboard.copy("\(entry.title)\n\n\(entry.body)")
                                #if os(iOS)
                                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                #endif
                            } label: {
                                Label("Copy Text", systemImage: "doc.on.doc")
                            }

                            Button {
                                entryToEdit = entry
                            } label: {
                                Label("Edit", systemImage: "pencil")
                            }
                        }

                        if !folder.protectsStructure {
                            Button(role: .destructive) {
                                entryToDelete = entry
                                showingDeleteConfirmation = true
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .padding()
        }
    }

    private var listView: some View {
        List { chapterRows }
    }

    /// The book screen: the book's header, then its contents, or a plain list of its chapters when the book has no
    /// usable contents. Auxiliary chapters have no place of their own: they play in order.
    private var bookView: some View {
        // Only the first evaluation of a screen writes log lines; later ones (after every saved place) only signpost.
        let first = !openMeasured && BooksPerf.openOnce("book.open")
        // Everything this evaluation of the body needs from the chapters is made here, once: the primary chapters in
        // reading order for the progress and Resume, and the chapter of each contents row by ID.
        let chapters = BooksPerf.measure("book.order", log: first) { folder.primaryChapters }
        let entriesByID = Dictionary(folder.entries.map { ($0.id, $0) }, uniquingKeysWith: { existing, _ in existing })
        let contents = BooksPerf.measure("book.contents", log: first) {
            BookContents.nodes(BookContents.items(in: folder.bookManifest), chapters: Set(entriesByID.keys))
        }
        return List {
            Section {
                BookHeader(folder: folder, chapters: chapters, logsTimings: first) {
                    if let entry = folder.resumeEntry(primaryChapters: chapters) {
                        chapterToOpen = ChapterOpening(entry, bookEntry: .resume)
                    }
                }
            }
            Section {
                if let contents {
                    let rows = Self.flatten(contents)
                    ForEach(rows) { row in
                        contentsRow(row, entriesByID: entriesByID)
                            .onAppear {
                                if row.id == rows.last?.id { BooksPerf.memory("chapter list, last row shown") }
                            }
                    }
                } else {
                    bookChapterRows
                }
            }
        }
        .onAppear {
            if !openMeasured {
                openMeasured = true
                BooksPerf.close("book.open", "\(folder.entries.count) chapters")
            }
            BooksPerf.memory("book screen shown")
        }
        .onDisappear {
            BooksPerf.memory("book screen left")
        }
    }

    private var finishedMark: some View {
        Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(.green)
            .accessibilityLabel("Finished")
    }

    /// The chapters of a book without usable contents: a title and the finished mark.
    @ViewBuilder private var bookChapterRows: some View {
        ForEach(sortedEntries) { entry in
            ChapterLink(entry: entry, auxiliary: $auxiliaryToShow) {
                HStack {
                    Text(entry.title)
                    if entry.finishedAt != nil {
                        Spacer()
                        finishedMark
                    }
                }
            }
            .contextMenu { unfinishedAction(for: entry) }
        }
    }

    /// A contents node and how deep it sits.
    private struct ContentsRow: Identifiable {
        var node: ContentsNode
        var depth: Int
        var id: String { node.id }
    }

    private static func flatten(_ nodes: [ContentsNode], depth: Int = 0) -> [ContentsRow] {
        nodes.flatMap { [ContentsRow(node: $0, depth: depth)] + flatten($0.children, depth: depth + 1) }
    }

    @ViewBuilder private func contentsRow(_ row: ContentsRow, entriesByID: [UUID: Entry]) -> some View {
        let label = Text(row.node.label.isEmpty ? "Untitled" : row.node.label)
            .padding(.leading, CGFloat(row.depth) * 16)
        if let id = row.node.entryID {
            let entry = entriesByID[id]
            Button {
                openContents(row.node)
            } label: {
                HStack {
                    label
                    Spacer(minLength: 0)
                    if let entry, entry.finishedAt != nil { finishedMark }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu { if let entry { unfinishedAction(for: entry) } }
        } else {
            label.font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
        }
    }

    /// Opens the target's chapter at its anchor, or at its start when the chapter no longer knows the anchor.
    private func openContents(_ node: ContentsNode) {
        guard let id = node.entryID, let entry = folder.entries.first(where: { $0.id == id }) else { return }
        // An auxiliary chapter shows from its start; the anchor is not used.
        if entry.readerKind == .sheet {
            auxiliaryToShow = entry
            return
        }
        var range: NSRange?
        if node.anchor != nil {
            let projection = entry.projection
            range = BookContents.openingRange(
                at: BookContents.offset(of: node.anchor, in: projection), in: projection)
        }
        // An item without an anchor, or whose anchor the chapter no longer knows, opens the chapter's start, not an
        // older place inside it.
        chapterToOpen = ChapterOpening(entry, range: range, bookEntry: .chapterStart)
    }

    @ViewBuilder private var chapterRows: some View {
        ForEach(sortedEntries) { entry in
            ChapterLink(entry: entry, auxiliary: $auxiliaryToShow) {
                HStack {
                    VStack(alignment: .leading) {
                        Text(entry.title)
                            .font(.headline)
                        if entry.isPrimary {
                            Text(entry.createdAt, style: .date)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                            Text("Auxiliary")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    if entry.finishedAt != nil {
                        Spacer()
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .accessibilityLabel("Finished")
                    }
                }
            }
            .contextMenu { unfinishedAction(for: entry) }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if !folder.protectsStructure {
                    Button(role: .destructive) {
                        entryToDelete = entry
                        showingDeleteConfirmation = true
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }

                if !entry.isReadOnly {
                    Button {
                        entryToEdit = entry
                    } label: {
                        Label("Edit", systemImage: "pencil")
                    }
                    .tint(.orange)

                    Button {
                        Clipboard.copy("\(entry.title)\n\n\(entry.body)")
                        #if os(iOS)
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        #endif
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    .tint(.blue)
                }
            }
        }
        .onMove(perform: moveEntries)
    }

    private func moveEntries(from source: IndexSet, to destination: Int) {
        guard !folder.protectsStructure else { return }
        var revisedEntries = sortedEntries
        revisedEntries.move(fromOffsets: source, toOffset: destination)

        for index in 0..<revisedEntries.count {
            revisedEntries[index].sortOrder = index
            revisedEntries[index].markAsUpdated()
        }

        try? modelContext.save()
    }

    private func importZip(from url: URL) {
        guard !folder.protectsStructure else { return }
        isImporting = true

        Task {
            do {
                // 1. Gain access to the file
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }

                let fm = FileManager.default
                let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
                defer { try? fm.removeItem(at: tempDir) }

                // 2. Unzip
                try fm.unzipItem(at: url, to: tempDir)

                // 3. Find manifest and content
                // The ZIP might have a top-level folder (from our export) or files directly
                var contentDir = tempDir
                let items = try fm.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
                if items.count == 1, items[0].hasDirectoryPath {
                    contentDir = items[0]
                }

                let manifestURL = contentDir.appendingPathComponent("manifest.json")
                guard fm.fileExists(atPath: manifestURL.path) else {
                    throw NSError(
                        domain: "Import", code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Manifest not found in archive"])
                }

                let manifestData = try Data(contentsOf: manifestURL)
                let manifest = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any]

                guard let title = manifest?["title"] as? String,
                    let textFile = manifest?["text_filename"] as? String
                else {
                    throw NSError(
                        domain: "Import", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid manifest format"])
                }

                // 4. Read text
                let textURL = try ImportArchive.file(textFile, in: contentDir)
                let body = try String(contentsOf: textURL, encoding: .utf8)

                for name in ["tokens_filename", "audio_filename"].compactMap({ manifest?[$0] as? String })
                where !name.isEmpty {
                    _ = try ImportArchive.file(name, in: contentDir)
                }

                // 5. Create Entry
                let maxOrder = folder.entries.map { $0.sortOrder }.max() ?? -1
                let newEntry = Entry(title: title, body: body, sortOrder: maxOrder + 1, folder: folder)
                newEntry.recordBodyIdentity()
                modelContext.insert(newEntry)

                // 6. Handle Tokens
                if let tokensFile = manifest?["tokens_filename"] as? String, !tokensFile.isEmpty {
                    let tokensURL = try ImportArchive.file(tokensFile, in: contentDir)
                    if fm.fileExists(atPath: tokensURL.path) {
                        // An archive keeps the timings of the text it holds.
                        newEntry.setTimings(try Data(contentsOf: tokensURL), for: newEntry.projection)
                    }
                }

                // 7. Handle Audio
                if let audioFile = manifest?["audio_filename"] as? String, !audioFile.isEmpty {
                    let audioURL = try ImportArchive.file(audioFile, in: contentDir)
                    if fm.fileExists(atPath: audioURL.path) {
                        let docsURL = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
                        // Use UUID for filename to avoid collisions and be consistent with TTSService
                        let ext = audioURL.pathExtension
                        let uniqueName = "\(UUID().uuidString).\(ext)"
                        let destinationURL = docsURL.appendingPathComponent(uniqueName)

                        try AudioLibrary.install(
                            audioURL, as: destinationURL, in: newEntry, tokens: newEntry.tokens,
                            timingsIdentity: newEntry.projection.identity, hash: try FileHashing.sha256(url: audioURL)
                        ) { $0.audioOrigin = .userFile(name: audioFile) }
                    }
                }

                await MainActor.run {
                    isImporting = false
                }

            } catch {
                await MainActor.run {
                    isImporting = false
                    importError = error.localizedDescription
                }
            }
        }
    }

    private func deleteEntry(_ entry: Entry) {
        guard !folder.protectsStructure else { return }
        withAnimation {
            DeletionService.delete(entry, in: modelContext)
        }
    }
}

/// A row that opens a chapter: the reader, or for an auxiliary chapter of a book a read-only sheet.
private struct ChapterLink<Label: View>: View {
    let entry: Entry
    @Binding var auxiliary: Entry?
    @ViewBuilder let label: () -> Label

    var body: some View {
        if entry.readerKind == .sheet {
            Button {
                auxiliary = entry
            } label: {
                label().contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            NavigationLink {
                ReaderView(entry: entry, bookEntry: .chapterStart)
            } label: {
                label()
            }
        }
    }
}

/// A chapter to open, and where: the start, or the place a contents target names.
struct ChapterOpening: Hashable {
    let entry: Entry
    let range: NSRange?
    /// How a book's reader is entered when `range` names no place.
    let bookEntry: BookEntryPoint?

    init(_ entry: Entry, range: NSRange? = nil, bookEntry: BookEntryPoint? = nil) {
        self.entry = entry
        self.range = range
        self.bookEntry = bookEntry
    }
}

/// The top of the book screen: cover, title, credits, how much is read, and "Resume".
private struct BookHeader: View {
    let folder: Folder
    /// The book's primary chapters in reading order, sorted once by the screen.
    let chapters: [Entry]
    /// Whether this evaluation writes log lines for its timings (the screen's first one) or only signposts.
    let logsTimings: Bool
    let resume: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            CoverView(
                title: folder.name, imageName: folder.coverImageName, size: 160, isFolder: false,
                iconName: nil)
            Text(folder.name)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
            if !folder.credits.isEmpty {
                Text(folder.credits.map(\.name).joined(separator: ", "))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            let progress = BooksPerf.measure("book.progress", log: logsTimings) { folder.bookProgress(in: chapters) }
            ProgressView(value: progress)
            Text("\(Int((progress * 100).rounded()))% read")
                .font(.caption)
                .foregroundStyle(.secondary)
            let resumeEntry = BooksPerf.measure("book.resume", log: logsTimings) {
                folder.resumeEntry(primaryChapters: chapters)
            }
            if let entry = resumeEntry {
                Button(action: resume) {
                    VStack(spacing: 2) {
                        Text("Resume").font(.headline)
                        Text(entry.title).font(.caption).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity)
        .listRowBackground(Color.clear)
    }
}
