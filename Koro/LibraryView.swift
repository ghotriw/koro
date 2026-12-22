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
    @Query private var unorderedFolders: [Folder]
    private var folders: [Folder] { unorderedFolders.inLibraryOrder() }
    @AppStorage("libraryDisplayMode") private var displayMode: DisplayMode = .grid

    @State private var showingAddFolder = false
    @State private var folderToDelete: DeletionQuestion<Folder>?
    @State private var showingDeleteConfirmation = false
    @State private var folderToEdit: Folder?
    @State private var showingSettings = false
    @State private var showingSync = false
    @State private var bookImport = BookImportController()
    @State private var showingBookImporter = false
    @State private var deleteError: String?
    /// The entry the mini-player opened.
    @State private var sessionEntry: Entry?

    let columns = [
        GridItem(.adaptive(minimum: 150, maximum: 200), spacing: 20)
    ]

    var body: some View {
        NavigationStack {
            Group {
                if displayMode == .grid {
                    gridView
                } else {
                    listView
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    BookImportBanner(controller: bookImport)
                    MiniPlayer(shownEntryID: nil) { sessionEntry = $0 }
                }
            }
            .alert(
                "Delete Folder",
                isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(deleteError ?? "")
            }
            .fileImporter(isPresented: $showingBookImporter, allowedContentTypes: [.epub]) { result in
                switch result {
                case .success(let url): bookImport.start(url, context: modelContext)
                case .failure: break
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard let url = BookImportController.epubs(in: urls).first else { return false }
                bookImport.start(url, context: modelContext)
                return true
            }
            .navigationDestination(item: $sessionEntry) { ReaderView(entry: $0) }
            .navigationTitle("Library")
            .onAppear {
                BooksPerf.close("library.open", "\(unorderedFolders.count) folders")
                BooksPerf.memory("library shown")
            }
            .sheet(isPresented: $showingSettings) {
                LibrarySettingsView()
                    .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showingSync) {
                SyncView()
            }
            .sheet(isPresented: $showingAddFolder) {
                FolderEditView { name, icon, imageName, continuous in
                    addFolder(name: name, icon: icon, imageName: imageName, continuous: continuous)
                }
            }
            .sheet(item: $folderToEdit) { folder in
                FolderEditView(folder: folder) { name, icon, imageName, continuous in
                    folder.name = name
                    folder.iconName = icon
                    folder.applyContinuousPlaybackChoice(continuous)
                    // The user's own choice replaces a cover that is still on its way.
                    if imageName != folder.coverImageName { folder.awaitedCoverHash = nil }

                    if let imageName {
                        // Delete old image if it exists and is different
                        if let old = folder.coverImageName, old != imageName {
                            CoverImageManager.shared.deleteImage(named: old)
                        }
                        folder.coverImageName = imageName
                        if let url = CoverImageManager.shared.getURL(for: imageName) {
                            folder.coverHash = try? FileHashing.sha256(url: url)
                        } else {
                            folder.coverHash = nil
                        }
                    } else {
                        if let old = folder.coverImageName {
                            CoverImageManager.shared.deleteImage(named: old)
                        }
                        folder.coverImageName = nil
                        folder.coverHash = nil
                    }

                    folder.markAsUpdated()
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
                            systemImage: FolderSyncController.shared.error == nil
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
                #if os(iOS)
                    ToolbarItem(placement: .navigationBarLeading) {
                        EditButton()
                    }
                #endif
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

    #if DEBUG
        private func debugImportTestBook() {
            Task {
                do {
                    try await DebugTestBook.importWithAudio(into: modelContext)
                } catch {
                    deleteError = error.localizedDescription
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
                    deleteError = error.localizedDescription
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
                        if let imageName = folder.coverImageName,
                            let url = CoverImageManager.shared.getURL(for: imageName),
                            let uiImage = PlatformImage(contentsOfFile: url.path)
                        {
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
            .onMove(perform: moveFolders)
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

    private func addFolder(name: String, icon: String, imageName: String?, continuous: Bool) {
        withAnimation {
            let maxOrder = folders.map { $0.sortOrder }.max() ?? -1
            let newFolder = Folder(name: name, sortOrder: maxOrder + 1, coverImageName: imageName, iconName: icon)
            if let imageName, let url = CoverImageManager.shared.getURL(for: imageName) {
                newFolder.coverHash = try? FileHashing.sha256(url: url)
            }
            newFolder.applyContinuousPlaybackChoice(continuous)
            modelContext.insert(newFolder)
        }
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
            deleteError = "The folder could not be deleted: \(error.localizedDescription)"
        }
    }

    private func moveFolders(from source: IndexSet, to destination: Int) {
        var revisedFolders = folders
        revisedFolders.move(fromOffsets: source, toOffset: destination)

        for reverseIndex in 0..<revisedFolders.count {
            revisedFolders[reverseIndex].sortOrder = reverseIndex
            revisedFolders[reverseIndex].markAsUpdated()
        }

        try? modelContext.save()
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
    @State private var coverImageName: String?
    @State private var continuousPlayback: Bool

    let onSave: (String, String, String?, Bool) -> Void

    let icons = [
        "folder.fill", "book.fill", "books.vertical.fill",
        "newspaper.fill", "doc.text.fill", "globe",
        "mic.fill", "antenna.radiowaves.left.and.right", "airpodspro",
        "graduationcap.fill", "briefcase.fill", "heart.fill",
    ]

    #if os(macOS)
        private let iconNames = [
            "Folder", "Book", "Books", "Newspaper", "Document", "Globe",
            "Microphone", "Broadcast", "AirPods", "Graduation Cap", "Briefcase", "Heart",
        ]
    #endif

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

    init(folder: Folder? = nil, onSave: @escaping (String, String, String?, Bool) -> Void) {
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
                            ForEach(icons, id: \.self) { icon in
                                Image(systemName: icon)
                                    .font(.title2)
                                    .padding(8)
                                    .background(selectedIcon == icon ? Color.accentColor.opacity(0.2) : Color.clear)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                    .onTapGesture {
                                        selectedIcon = icon
                                    }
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
            #if os(macOS)
                .navigationTitle(isEditing ? "Edit Folder" : "New Folder")
            #else
                .navigationTitle(name.isEmpty ? "New Folder" : "Edit Folder")
            #endif
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: dialogConfirmationPlacement) {
                    Button("Save") {
                        let now = Values(folder)
                        onSave(
                            name == started.name && isEditing ? now.name : name,
                            selectedIcon == started.icon ? now.icon : selectedIcon,
                            coverImageName == started.cover ? now.cover : coverImageName,
                            continuousPlayback == started.continuous ? now.continuous : continuousPlayback)
                        pendingCover = nil
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onDisappear { discardPendingCover() }
            .alert("Couldn’t load cover image", isPresented: $coverError) {
                Button("OK", role: .cancel) {}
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
                case .failure(let error):
                    print("File import failed: \(error.localizedDescription)")
                }
            }
            .onChange(of: selectedItem) { _, newItem in
                Task {
                    if let data = try? await newItem?.loadTransferable(type: Data.self),
                        let image = PlatformImage(data: data)
                    {
                        updateCoverImage(image)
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
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @AppStorage("libraryDisplayMode") private var libraryDisplayMode: DisplayMode = .grid
    @AppStorage("entryDisplayMode") private var entryDisplayMode: DisplayMode = .grid

    @AppStorage(RememberedSpeech.voiceKey) private var voice = RememberedSpeech.initialVoice
    private var voiceName: String {
        "\(SpeechEngineKind(voiceID: voice).title) · \(PhononVoices.name(fromVoiceID: voice) ?? TTSService.VoiceInfo.kokoro(id: voice).name)"
    }

    @Environment(LibraryLauncher.self) private var launcher: LibraryLauncher?
    @State private var isExporting = false
    @State private var exportItems: [URL] = []
    @State private var isSharing = false
    @State private var confirmingErase = false
    /// Entries whose audio is not in the backup just made.
    @State private var damagedAudio: [String]?

    @State private var showingImporter = false
    @State private var isImporting = false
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
                    .disabled(isExporting || isImporting)

                    Button(action: { showingImporter = true }) {
                        HStack {
                            Label("Import Full Backup", systemImage: "square.and.arrow.down")
                            Spacer()
                            if isImporting {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isExporting || isImporting)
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
                        .disabled(isExporting || isImporting || launcher == nil)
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
                ShareSheet(activityItems: exportItems)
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
                Button("Cancel", role: .cancel) {}
            } message: { titles in
                Text(
                    "The audio files of these entries are damaged on this device, so the backup does not have them: "
                        + titles.prefix(5).joined(separator: ", ")
                        + (titles.count > 5 ? " and \(titles.count - 5) more." : ".") + " Everything else is in it.")
            }
            .alert("Error", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                if let actionError {
                    Text(actionError)
                }
            }
        }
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
        isImporting = true
        actionError = nil

        // Library work, so that erasing the library stops it and waits for its end, also after this screen is closed.
        LibraryActivity.shared.run {
            do {
                try await BackupManager.shared.restoreBackup(from: url, modelContext: modelContext)
                await MainActor.run {
                    self.isImporting = false
                    dismiss()
                }
            } catch {
                await MainActor.run {
                    self.actionError = error.localizedDescription
                    self.isImporting = false
                }
            }
        }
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
