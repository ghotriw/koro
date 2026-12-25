import KoroLibrary
import KoroModels
import PhotosUI
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

enum DisplayMode: String, CaseIterable {
    case list = "list"
    case grid = "grid"

    var icon: String {
        switch self {
        case .list: return "list.bullet"
        case .grid: return "square.grid.2x2"
        }
    }
}

/// The question before something is deleted. Its text is made when it is asked: a sync can delete the item meanwhile, and
/// a deleted model must not be read.
struct DeletionQuestion<Item> {
    let item: Item
    let text: String
}

struct LibraryView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(LibraryActivity.self) private var activity
    @Environment(FolderSyncController.self) private var folderSync
    @Environment(LibraryLauncher.self) private var launcher: LibraryLauncher?
    @Query private var unorderedFolders: [Folder]
    private var folders: [Folder] { unorderedFolders.byLastActivity() }
    @AppStorage("libraryDisplayMode") private var displayMode: DisplayMode = .grid

    @State private var showingAddFolder = false
    @State private var folderToDelete: DeletionQuestion<Folder>?
    @State private var showingDeleteConfirmation = false
    @State private var folderToEdit: Folder?
    @State private var showingSettings = false
    @State private var showingSync = false
    @State private var bookImport = BookImportController()
    @State private var showingBookImporter = false
    @State private var changeError: String?
    @State private var openedBackups = OpenedBackups()
    @State private var restore = BackupRestoreController()
    /// The entry the mini-player opened.
    @State private var sessionEntry: Entry?

    let columns = [
        GridItem(.adaptive(minimum: 150, maximum: 200), spacing: 20)
    ]

    /// A file can be opened while any screen is shown, so what comes of it is outside the stack.
    var body: some View {
        VStack(spacing: 0) {
            library
            BookImportBanner(controller: bookImport)
        }
        .onChange(of: launcher?.openedFiles, initial: true) { takeOpenedFiles() }
        .onChange(of: restore.isRunning) { showWaitingBackups() }
        .sheet(
            isPresented: $showingSettings,
            onDismiss: showWaitingBackups,
            content: {
                LibrarySettingsView(openedBackups: $openedBackups, restore: restore)
                    .presentationDetents([.medium, .large])
            })
    }

    private var library: some View {
        NavigationStack {
            Group {
                if displayMode == .grid {
                    gridView
                } else {
                    listView
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                MiniPlayer(shownEntryID: nil) { sessionEntry = $0 }
            }
            .alert(
                "Couldn’t Change the Library",
                isPresented: Binding(get: { changeError != nil }, set: { if !$0 { changeError = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(changeError ?? "")
            }
            .fileImporter(isPresented: $showingBookImporter, allowedContentTypes: [.epub]) { result in
                switch result {
                case .success(let url): bookImport.start([url], context: modelContext, activity: activity)
                case .failure(let error): changeError = error.localizedDescription
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                let books = BookImportController.epubs(in: urls)
                bookImport.start(books, context: modelContext, activity: activity)
                return !books.isEmpty
            }
            .navigationDestination(item: $sessionEntry) { ReaderView(entry: $0) }
            .navigationTitle("Library")
            .onAppear {
                BooksPerf.close("library.open", "\(unorderedFolders.count) folders")
                BooksPerf.memory("library shown")
            }
            .sheet(isPresented: $showingSync) {
                SyncView()
            }
            .sheet(isPresented: $showingAddFolder) {
                FolderEditView { properties in
                    try withAnimation { _ = try LibraryCommands.addFolder(properties, in: modelContext) }
                }
            }
            .sheet(item: $folderToEdit) { folder in
                FolderEditView(folder: folder) { properties in
                    try LibraryCommands.change(folder, to: properties, in: modelContext)
                }
                .keepsInLibrary([folder.id])
            }
            .alert("Delete Folder", isPresented: $showingDeleteConfirmation, presenting: folderToDelete) { question in
                Button("Delete", role: .destructive) {
                    deleteFolder(question.item)
                }
                Button("Cancel", role: .cancel) {
                    folderToDelete = nil
                }
            } message: { question in
                Text(question.text)
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    NavigationLink {
                        NotesView()
                    } label: {
                        Label("Notes", systemImage: "note.text")
                    }

                    Button(action: { showingSync = true }) {
                        Label(
                            "Sync",
                            systemImage: folderSync.error == nil
                                ? "arrow.triangle.2.circlepath" : "exclamationmark.arrow.triangle.2.circlepath")
                    }

                    Button(action: { showingSettings = true }) {
                        Label("Settings", systemImage: "gear")
                    }

                    Menu {
                        Button(action: { showingAddFolder = true }) {
                            Label("New Folder", systemImage: "folder.badge.plus")
                        }
                        Button(action: { showingBookImporter = true }) {
                            Label("Import Book (EPUB)…", systemImage: "book.closed")
                        }
                        .disabled(bookImport.isRunning)
                        #if DEBUG
                            Divider()
                            Button("Debug: Import Test Book With Audio") { debugImportTestBook() }
                            Button("Debug: Install Audio for the Last Chapter") { debugInstallLastAudio() }
                        #endif
                    } label: {
                        Label("Add", systemImage: "plus")
                    }
                }
            }
            .overlay {
                if folders.isEmpty {
                    ContentUnavailableView(
                        "No Folders", systemImage: "folder.badge.plus",
                        description: Text("Tap the + button to create a new folder."))
                }
            }
        }
    }

    /// Imports the books, and lets the settings ask about the backups and restore them.
    private func takeOpenedFiles() {
        guard let files = launcher?.takeOpenedFiles(), !files.isEmpty else { return }
        bookImport.start(BookImportController.epubs(in: files), context: modelContext, activity: activity)
        openedBackups.add(files)
        showWaitingBackups()
    }

    /// Not while one is being restored: the user may have closed the settings meanwhile.
    private func showWaitingBackups() {
        if !openedBackups.waiting.isEmpty, !restore.isRunning { showingSettings = true }
    }

    #if DEBUG
        private func debugImportTestBook() {
            Task {
                do {
                    try await DebugTestBook.importWithAudio(into: modelContext)
                } catch {
                    changeError = error.localizedDescription
                }
            }
        }

        private func debugInstallLastAudio() {
            Task {
                do {
                    guard let folder = DebugTestBook.latest(in: modelContext) else {
                        throw DebugTestBook.Failure.notImported
                    }
                    try await DebugTestBook.installLastAudio(in: folder)
                } catch {
                    changeError = error.localizedDescription
                }
            }
        }
    #endif

    private var gridView: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 25) {
                ForEach(folders) { folder in
                    NavigationLink(destination: FolderView(folder: folder)) {
                        CoverView(
                            title: folder.name,
                            imageName: folder.coverImageName,
                            size: 160,
                            isFolder: true,
                            iconName: folder.iconName
                        )
                        .overlay(alignment: .topTrailing) {
                            if folder.entries.count > 0 {
                                Text("\(folder.entries.count)")
                                    .font(.caption2.bold())
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.ultraThinMaterial)
                                    .clipShape(Capsule())
                                    .padding(8)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button {
                            folderToEdit = folder
                        } label: {
                            Label("Edit", systemImage: "pencil")
                        }

                        Button(role: .destructive) {
                            folderToDelete = question(about: folder)
                            showingDeleteConfirmation = true
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            .padding()
        }
    }

    private var listView: some View {
        List {
            ForEach(folders) { folder in
                NavigationLink(destination: FolderView(folder: folder)) {
                    HStack(spacing: 12) {
                        if let uiImage = CoverImageManager.shared.image(named: folder.coverImageName) {
                            Image(platformImage: uiImage)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 32, height: 32)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        } else {
                            Image(systemName: folder.iconName)
                                .foregroundColor(stableColor(for: folder.name))
                                .font(.title3)
                                .frame(width: 32)
                        }

                        VStack(alignment: .leading) {
                            Text(folder.name)
                                .font(.headline)
                            Text("\(folder.entries.count) entries")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        folderToDelete = question(about: folder)
                        showingDeleteConfirmation = true
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }

                    Button {
                        folderToEdit = folder
                    } label: {
                        Label("Edit", systemImage: "pencil")
                    }
                    .tint(.orange)
                }
            }
        }
    }

    private func stableColor(for title: String) -> Color {
        var hash: UInt32 = 0
        for byte in title.utf8 {
            hash = (hash &+ UInt32(byte)).shl(5) &- (hash &+ UInt32(byte))
        }
        let hue = Double(abs(Int(hash)) % 360) / 360.0
        return Color(hue: hue, saturation: 0.4, brightness: 0.8)
    }

    private func question(about folder: Folder) -> DeletionQuestion<Folder> {
        DeletionQuestion(
            item: folder,
            text:
                "Are you sure you want to delete '\(folder.name)' and all its \(folder.entries.count) entries? This action cannot be undone."
        )
    }

    private func deleteFolder(_ folder: Folder) {
        // A sync deleted it while the question was open.
        guard folder.modelContext != nil else { return }
        do {
            try withAnimation {
                try DeletionService.delete(folder, in: modelContext)
            }
        } catch {
            changeError = "The folder could not be deleted: \(error.localizedDescription)"
        }
    }
}

struct FolderEditView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var selectedIcon: String
    @State private var selectedItem: PhotosPickerItem?
    @State private var showingFileImporter = false
    @State private var pendingCover: String?
    @State private var coverError = false
    @State private var saveError: String?
    @State private var coverImageName: String?
    @State private var continuousPlayback: Bool

    /// Stores the properties. When it throws, the editor stays open with what the user entered.
    let onSave: (LibraryCommands.FolderProperties) throws -> Void

    let icons = [
        "folder.fill", "book.fill", "books.vertical.fill",
        "newspaper.fill", "doc.text.fill", "globe",
        "mic.fill", "antenna.radiowaves.left.and.right", "airpodspro",
        "graduationcap.fill", "briefcase.fill", "heart.fill",
    ]

    private let iconNames = [
        "Folder", "Book", "Books", "Newspaper", "Document", "Globe",
        "Microphone", "Broadcast", "AirPods", "Graduation Cap", "Briefcase", "Heart",
    ]

    private let folder: Folder?
    private var isEditing: Bool { folder != nil }
    /// What the user started from: what they left alone is saved as it is now, since a sync may have changed it.
    @State private var started: Values

    private struct Values {
        var name: String
        var icon: String
        var cover: String?
        var continuous: Bool

        init(_ folder: Folder?) {
            name = folder?.name ?? ""
            icon = folder?.iconName ?? "folder.fill"
            cover = folder?.coverImageName
            continuous = folder?.continuousPlayback ?? true
        }
    }

    init(folder: Folder? = nil, onSave: @escaping (LibraryCommands.FolderProperties) throws -> Void) {
        let values = Values(folder)
        _started = State(initialValue: values)
        _continuousPlayback = State(initialValue: values.continuous)
        _name = State(initialValue: values.name)
        _selectedIcon = State(initialValue: values.icon)
        _coverImageName = State(initialValue: values.cover)
        self.folder = folder
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Spacer()
                        CoverView(
                            title: name.isEmpty ? "New Folder" : name,
                            imageName: coverImageName,
                            size: 120,
                            isFolder: true,
                            iconName: selectedIcon
                        )
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                    .padding(.vertical)

                    Menu {
                        PhotosPicker(selection: $selectedItem, matching: .images) {
                            Label("Choose from Photos", systemImage: "photo.on.rectangle")
                        }

                        Button {
                            showingFileImporter = true
                        } label: {
                            Label("Choose from Files", systemImage: "folder")
                        }
                    } label: {
                        Label(coverImageName == nil ? "Set Cover Image" : "Change Cover Image", systemImage: "photo")
                            .frame(maxWidth: .infinity)
                    }

                    if coverImageName != nil {
                        Button(role: .destructive) {
                            discardPendingCover()
                            coverImageName = nil
                        } label: {
                            Text("Remove Cover Image")
                                .frame(maxWidth: .infinity)
                        }
                    }
                }

                Section("Folder Details") {
                    TextField("Name", text: $name)
                        #if os(macOS)
                            .multilineTextAlignment(.leading)
                        #endif
                    #if os(macOS)
                        Picker("Icon", selection: $selectedIcon) {
                            ForEach(Array(zip(icons, iconNames)), id: \.0) { icon, name in
                                Label(name, systemImage: icon).tag(icon)
                            }
                        }
                        .pickerStyle(.menu)
                    #endif
                }

                Section {
                    Toggle("Continuous Playback", isOn: $continuousPlayback)
                } footer: {
                    Text("When an entry ends, the next one in the folder starts.")
                }

                #if os(iOS)
                    Section("Icon") {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 44))], spacing: 20) {
                            ForEach(Array(zip(icons, iconNames)), id: \.0) { icon, name in
                                Button {
                                    selectedIcon = icon
                                } label: {
                                    Image(systemName: icon)
                                        .font(.title2)
                                        .padding(8)
                                        .background(selectedIcon == icon ? Color.accentColor.opacity(0.2) : Color.clear)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                }
                                // Without a style of its own a tap anywhere in the row presses every button in it.
                                .buttonStyle(.plain)
                                .accessibilityLabel(name)
                                .accessibilityAddTraits(selectedIcon == icon ? .isSelected : [])
                            }
                        }
                        .padding(.vertical, 8)
                    }
                #endif
            }
            #if os(macOS)
                .formStyle(.grouped)
                .frame(width: 460, height: 480)
            #endif
            .navigationTitle(isEditing ? "Edit Folder" : "New Folder")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: dialogConfirmationPlacement) {
                    Button("Save") {
                        let now = Values(folder)
                        do {
                            try onSave(
                                LibraryCommands.FolderProperties(
                                    name: name == started.name && isEditing ? now.name : name,
                                    icon: selectedIcon == started.icon ? now.icon : selectedIcon,
                                    cover: coverImageName == started.cover ? now.cover : coverImageName,
                                    continuousPlayback: continuousPlayback == started.continuous
                                        ? now.continuous : continuousPlayback))
                            pendingCover = nil
                            dismiss()
                        } catch {
                            saveError = error.localizedDescription
                        }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onDisappear { discardPendingCover() }
            .alert("Couldn’t load cover image", isPresented: $coverError) {
                Button("OK", role: .cancel) {}
            }
            .alert(
                "Couldn’t Save the Folder",
                isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(saveError ?? "")
            }
            .fileImporter(isPresented: $showingFileImporter, allowedContentTypes: [.image]) { result in
                switch result {
                case .success(let url):
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }

                    if let data = try? Data(contentsOf: url),
                        let image = PlatformImage(data: data)
                    {
                        updateCoverImage(image)
                    } else {
                        coverError = true
                    }
                case .failure:
                    coverError = true
                }
            }
            .onChange(of: selectedItem) { _, newItem in
                guard let newItem else { return }
                Task {
                    if let data = try? await newItem.loadTransferable(type: Data.self),
                        let image = PlatformImage(data: data)
                    {
                        updateCoverImage(image)
                    } else {
                        coverError = true
                    }
                }
            }
        }
    }

    private func updateCoverImage(_ image: PlatformImage) {
        guard let name = CoverImageManager.shared.saveImage(image) else {
            coverError = true
            return
        }
        discardPendingCover()
        pendingCover = name
        coverImageName = name
    }

    private func discardPendingCover() {
        CoverImageManager.shared.deleteImage(named: pendingCover)
        pendingCover = nil
    }
}

struct LibrarySettingsView: View {
    @Binding var openedBackups: OpenedBackups
    let restore: BackupRestoreController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(LibraryActivity.self) private var activity
    @AppStorage("libraryDisplayMode") private var libraryDisplayMode: DisplayMode = .grid
    @AppStorage("entryDisplayMode") private var entryDisplayMode: DisplayMode = .grid

    @AppStorage(RememberedSpeech.voiceKey) private var voice = RememberedSpeech.initialVoice
    private var voiceName: String {
        "\(SpeechEngineKind(voiceID: voice).title) · \(PhononVoices.name(fromVoiceID: voice) ?? VoiceInfo.kokoro(id: voice).name)"
    }

    @Environment(LibraryLauncher.self) private var launcher: LibraryLauncher?
    @State private var isExporting = false
    @State private var exportItems: [URL] = []
    @State private var isSharing = false
    @State private var confirmingErase = false
    /// Entries whose audio is not in the backup just made.
    @State private var damagedAudio: [String]?

    @State private var showingImporter = false
    @State private var actionError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section(header: Text("Appearance")) {
                    Picker("Library View", selection: $libraryDisplayMode) {
                        ForEach(DisplayMode.allCases, id: \.self) { mode in
                            Label(mode.rawValue.capitalized, systemImage: mode.icon)
                                .tag(mode)
                        }
                    }

                    Picker("Entries View", selection: $entryDisplayMode) {
                        ForEach(DisplayMode.allCases, id: \.self) { mode in
                            Label(mode.rawValue.capitalized, systemImage: mode.icon)
                                .tag(mode)
                        }
                    }
                }

                Section {
                    NavigationLink {
                        AudioSettingsForm(folder: nil)
                    } label: {
                        LabeledContent("Audio Settings") { Text(voiceName) }
                    }
                }

                Section(header: Text("Data Management")) {
                    Button(action: exportBackup) {
                        HStack {
                            Label("Export Full Backup", systemImage: "square.and.arrow.up")
                            Spacer()
                            if isExporting {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isExporting || restore.isRunning)

                    Button(action: { showingImporter = true }) {
                        HStack {
                            Label("Import Full Backup", systemImage: "square.and.arrow.down")
                            Spacer()
                            if restore.isRunning {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isExporting || restore.isRunning)
                }

                if !ModelStore.shared.packs.isEmpty {
                    Section(header: Text("Speech Models")) {
                        ForEach(ModelStore.shared.packsInEngineOrder, id: \.id) { pack in
                            ModelDownloadRow(modelID: pack.id, title: pack.id.capitalized, allowsRemoval: true)
                        }
                    }
                }

                Section {
                    Button("Erase Library…", role: .destructive) { confirmingErase = true }
                        .disabled(isExporting || restore.isRunning || launcher == nil)
                }
            }
            #if os(macOS)
                .formStyle(.grouped)
                .frame(width: 410, height: 460)
            #endif
            .navigationTitle("Settings")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: dialogConfirmationPlacement) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .sheet(isPresented: $isSharing) {
                ShareSheet(archives: exportItems)
            }
            .sheet(isPresented: $confirmingErase) {
                EraseLibraryConfirmation {
                    confirmingErase = false
                    launcher?.erase()
                }
            }
            .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.korobackup]) { result in
                switch result {
                case .success(let url):
                    importBackup(from: url)
                case .failure(let error):
                    actionError = error.localizedDescription
                }
            }
            .alert(
                "Damaged Audio Was Left Out",
                isPresented: Binding(get: { damagedAudio != nil }, set: { if !$0 { damagedAudio = nil } }),
                presenting: damagedAudio
            ) { _ in
                Button("Save the Backup") { isSharing = true }
                Button("Cancel", role: .cancel) {
                    for archive in exportItems { ScratchFolder.remove(containing: archive) }
                }
            } message: { titles in
                Text(
                    "The audio files of these entries are damaged on this device, so the backup does not have them: "
                        + titles.prefix(5).joined(separator: ", ")
                        + (titles.count > 5 ? " and \(titles.count - 5) more." : ".") + " Everything else is in it.")
            }
            .alert(
                "Restore This Backup?",
                isPresented: Binding(
                    get: { openedBackups.asked != nil }, set: { if !$0 { openedBackups.answered() } }),
                presenting: openedBackups.asked
            ) { url in
                Button("Restore") { importBackup(from: url) }
                Button("Cancel", role: .cancel) { OpenedFile.discard(url) }
            } message: { url in
                Text("What “\(url.lastPathComponent)” has is added to the library. Newer changes on this device stay.")
            }
            .onChange(of: restore.isRunning) {
                // A failure is shown here, and so is the question about the next one.
                if !restore.isRunning, restore.error == nil, openedBackups.waiting.isEmpty, openedBackups.asked == nil {
                    dismiss()
                }
            }
            .task(id: canAskAboutBackup) {
                // The question before it, or its error, has to close first.
                guard canAskAboutBackup, (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
                openedBackups.askAboutNext()
            }
            .alert(
                "Error",
                isPresented: Binding(
                    get: { shownError != nil },
                    set: { if !$0 { (actionError, restore.error) = (nil, nil) } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(shownError ?? "")
            }
        }
    }

    private var shownError: String? { actionError ?? restore.error }

    private var canAskAboutBackup: Bool {
        !openedBackups.waiting.isEmpty && openedBackups.asked == nil && !isExporting && !restore.isRunning && !isSharing
            && damagedAudio == nil && shownError == nil && !confirmingErase && !showingImporter
    }

    private func exportBackup() {
        isExporting = true
        actionError = nil

        Task {
            do {
                var damaged: [String] = []
                let url = try await BackupManager.shared.createBackup(modelContext: modelContext) { damaged = $0 }
                self.exportItems = [url]
                if damaged.isEmpty {
                    self.isSharing = true
                } else {
                    // The backup is offered once this was read.
                    self.damagedAudio = damaged
                }
                self.isExporting = false
            } catch {
                self.actionError = error.localizedDescription
                self.isExporting = false
            }
        }
    }

    private func importBackup(from url: URL) {
        actionError = nil
        restore.start(url, context: modelContext, activity: activity)
    }
}

/// Asks the user to type `word` before the library of this device is erased.
struct EraseLibraryConfirmation: View {
    static let word = "DELETE"

    /// Exactly the word: case-sensitive, nothing around it.
    static func accepts(_ typed: String) -> Bool { typed == word }

    @Environment(\.dismiss) private var dismiss
    @State private var typed = ""
    let erase: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(
                        "This deletes the whole library on this device: every folder, entry, note, book and "
                            + "reading position, and the audio, covers and imported books. It cannot be undone."
                    )
                    Text(
                        "Downloaded voice models and the app's settings stay. Other devices are not affected: "
                            + "choosing the sync folder again afterwards brings the library back to this device."
                    )
                    Text("If this data matters, export a full backup first.")
                        .fontWeight(.semibold)
                }
                Section("Type \(Self.word) to confirm") {
                    TextField(Self.word, text: $typed)
                        #if os(iOS)
                            .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                }
                Section {
                    Button("Erase Library", role: .destructive, action: erase)
                        .disabled(!Self.accepts(typed))
                }
            }
            #if os(macOS)
                .formStyle(.grouped)
                .frame(width: 410, height: 460)
            #endif
            .navigationTitle("Erase Library")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

#Preview {
    LibraryView()
        .modelContainer(for: [Folder.self, Entry.self, Tombstone.self, Note.self], inMemory: true)
}

extension UInt32 {
    fileprivate func shl(_ bits: UInt32) -> UInt32 {
        return (self << bits) | (self >> (32 - bits))
    }
}
