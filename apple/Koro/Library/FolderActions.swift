import KoroBindings
import PhotosUI
import SwiftUI

/// What the user is about to do with a folder of a list. The sheets and questions are in `folderActions`.
@Observable
final class FolderActions {
    var isAdding = false
    var edited: Folder?
    var moved: Folder?
    /// As it was when the user was asked: if what is in it changes meanwhile, the core deletes nothing.
    var deleted: Folder?
}

struct FolderMenu: View {
    let folder: Folder
    let actions: FolderActions

    var body: some View {
        Button("Edit", systemImage: "pencil") { actions.edited = folder }
        Button("Move to…", systemImage: "folder") { actions.moved = folder }
        Divider()
        Button("Delete", systemImage: "trash", role: .destructive) { actions.deleted = folder }
    }
}

extension View {
    /// The sheets and questions of `actions`. New folders are made in `parent`, or at the top.
    func folderActions(_ actions: FolderActions, parent: String? = nil) -> some View {
        modifier(FolderActionsModifier(actions: actions, parent: parent))
    }
}

private struct FolderActionsModifier: ViewModifier {
    @Bindable var actions: FolderActions
    let parent: String?
    @Environment(LibraryModel.self) private var library
    @Environment(WindowModel.self) private var window

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $actions.isAdding) { FolderEditor(folder: nil, parent: parent) }
            .sheet(item: $actions.edited) { FolderEditor(folder: $0, parent: nil) }
            .sheet(item: $actions.moved) { MoveSheet(item: .folder($0)) }
            .alert(
                "Delete “\(actions.deleted?.name ?? "")”?", isPresented: .isSet($actions.deleted),
                presenting: actions.deleted
            ) { folder in
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) {
                    library.change(in: window) { try $0.deleteFolder(id: folder.id, agreed: folder.members) }
                }
            } message: {
                Text(Self.warning(about: $0))
            }
    }

    private static func warning(about folder: Folder) -> String {
        let contents = folder.contents
        let parts = [
            (contents.folders, "folder", "folders"), (contents.books, "book", "books"),
            (contents.entries, "entry", "entries"),
        ].filter { $0.0 > 0 }.map { "\($0.0) \($0.0 == 1 ? $0.1 : $0.2)" }
        let inside = parts.isEmpty ? "" : "With \(parts.formatted(.list(type: .and))) in it. "
        return inside + "This cannot be undone."
    }
}

// MARK: - Properties

struct FolderEditor: View {
    let folder: Folder?
    let parent: String?

    @Environment(LibraryModel.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var icon: String
    @State private var isContinuous: Bool
    @State private var cover = CoverChoice.unchanged
    @State private var photo: PhotosPickerItem?
    @State private var isChoosingFile = false
    /// The photo can be in iCloud.
    @State private var isLoadingPhoto = false
    /// As `photo`, from Files.
    @State private var file: URL?
    @State private var isSaving = false
    @State private var error: String?

    private enum CoverChoice: Equatable {
        case unchanged, none
        case image(Data)
    }

    private static let icons = [
        ("folder.fill", "Folder"), ("book.fill", "Book"), ("books.vertical.fill", "Books"),
        ("newspaper.fill", "Newspaper"), ("doc.text.fill", "Document"), ("globe", "Globe"),
        ("mic.fill", "Microphone"), ("antenna.radiowaves.left.and.right", "Broadcast"), ("airpodspro", "AirPods"),
        ("graduationcap.fill", "Graduation Cap"), ("briefcase.fill", "Briefcase"), ("heart.fill", "Heart"),
    ]

    init(folder: Folder?, parent: String?) {
        self.folder = folder
        self.parent = parent
        _name = State(initialValue: folder?.name ?? "")
        _icon = State(initialValue: folder?.icon ?? "folder.fill")
        _isContinuous = State(initialValue: folder?.continuousPlayback ?? true)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section { coverSection }
                Section { TextField("Name", text: $name) }
                Section {
                    Toggle("Continuous Playback", isOn: $isContinuous)
                } footer: {
                    Text("When an entry ends, the next one in the folder starts.")
                }
                if folder?.kind != .book {
                    Section {
                        Picker("Icon", selection: $icon) {
                            ForEach(Self.icons, id: \.0) { Label($0.1, systemImage: $0.0).tag($0.0) }
                        }
                    }
                }
            }
            .koroControls()
            .disabled(isSaving)
            .editorSize()
            .navigationTitle(folder == nil ? "New Folder" : folder?.kind == .book ? "Edit Book" : "Edit Folder")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(isSaving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(isSaving || isLoadingPhoto || trimmedName.isEmpty)
                }
            }
            .fileImporter(isPresented: $isChoosingFile, allowedContentTypes: [.image]) { result in
                guard case .success(let file) = result else { return }
                forgetPhoto()
                (self.file, isLoadingPhoto) = (file, true)
                Task { [isBook = folder?.kind == .book] in
                    let image = await blocking { try? FileAccess.reading(file, longest: FileAccess.short) { Images.cover(of: $0, book: isBook) } }
                    guard file == self.file else { return }
                    forgetPhoto()
                    use(image)
                }
            }
            .onChange(of: photo) { _, photo in
                guard let photo else { return }
                (file, isLoadingPhoto) = (nil, true)
                Task {
                    let image = (try? await photo.loadTransferable(type: Data.self))
                        .flatMap { Images.cover(of: $0, book: folder?.kind == .book) }
                    // Another one was chosen meanwhile.
                    guard photo == self.photo else { return }
                    isLoadingPhoto = false
                    use(image)
                }
            }
            .alert("The folder was not saved", isPresented: .isSet($error), presenting: error) { _ in
            } message: {
                Text($0)
            }
        }
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    @ViewBuilder private var coverSection: some View {
        preview
            .accessibilityHidden(true)
            .frame(maxWidth: .infinity)
            .overlay { if isLoadingPhoto { ProgressView() } }
        PhotosPicker("Choose from Photos…", selection: $photo, matching: .images).koroActionText()
        Button("Choose from Files…") { isChoosingFile = true }.koroActionText()
        if cover == .unchanged ? folder?.cover != nil : cover != .none {
            Button("Remove Cover", role: .destructive) {
                forgetPhoto()
                cover = .none
            }
        }
    }

    /// As the library will show it.
    @ViewBuilder private var preview: some View {
        let isBook = folder?.kind == .book
        let symbol = isBook ? "book.fill" : icon
        let count = folder?.itemCount ?? 0
        if case .image(let data) = cover, let image = CGImageSourceCreateWithData(data as CFData, nil)
            .flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) })
        {
            FolderArt(
                name: name, image: image, symbol: symbol, isBook: isBook, count: count, width: 150, height: isBook ? 225 : 150)
        } else {
            FolderCover(
                name: name, path: cover == .unchanged ? folder?.cover : nil, symbol: symbol, isBook: isBook,
                authors: folder?.authors ?? "", count: count, width: 150, height: isBook ? 225 : 150)
        }
    }

    /// Another choice came after it: a photo that is still on its way must not replace that one.
    private func forgetPhoto() {
        (photo, file) = (nil, nil)
        isLoadingPhoto = false
    }

    private func use(_ image: Data?) {
        if let image { cover = .image(image) } else { error = "The image could not be read." }
    }

    /// When it fails, the editor stays open with what the user entered.
    private func save() {
        isSaving = true
        let new = FolderProperties(name: name == folder?.name ? name : trimmedName, icon: icon, continuousPlayback: isContinuous)
        let image: Data? = if case .image(let data) = cover { data } else { nil }
        let changesCover = cover != .unchanged
        Task {
            defer { isSaving = false }
            do {
                try await library.inOrder { [folder, parent] core in
                    guard let folder else {
                        _ = try core.addFolder(new: new, cover: image, parent: parent)
                        return
                    }
                    let from = FolderProperties(
                        name: folder.name, icon: folder.icon, continuousPlayback: folder.continuousPlayback)
                    let cover = changesCover ? image.map { CoverChange.set($0) } ?? .remove : nil
                    try core.changeFolder(id: folder.id, from: from, to: new, cover: cover)
                }
                dismiss()
            } catch {
                self.error = error.text
            }
        }
    }
}

// MARK: - Moving

/// Where a folder, a book or an entry can be put: every folder, but not a folder into itself or what is inside it.
struct MoveSheet: View {
    enum Item {
        case folder(Folder)
        /// It is always in a folder, so the top of the library is no place for it.
        case entry(Entry)
    }

    let item: Item
    @Environment(LibraryModel.self) private var library
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if case .folder = item { row(nil, depth: 0) }
                ForEach(places, id: \.folder.id) { row($0.folder, depth: $0.depth) }
            }
            .koroControls()
            .overlay {
                if places.isEmpty, case .entry = item { ContentUnavailableView("No Other Folder", systemImage: "folder") }
            }
            .editorSize(width: 420, height: 420)
            .navigationTitle("Move “\(name)”")
            .inlineTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }

    private var name: String {
        switch item {
        case .folder(let folder): folder.name
        case .entry(let entry): entry.title
        }
    }

    private var current: String? {
        switch item {
        case .folder(let folder): folder.parent
        case .entry(let entry): entry.folder
        }
    }

    private var places: [(folder: Folder, depth: Int)] {
        var found: [(Folder, Int)] = []
        let (moved, depth): (String?, Int) = if case .folder(let folder) = item { (folder.id, 1) } else { (nil, 0) }
        func add(_ parent: String?, depth: Int) {
            for folder in library.folders(in: parent) where folder.kind != .book && folder.id != moved {
                found.append((folder, depth))
                add(folder.id, depth: depth + 1)
            }
        }
        add(nil, depth: depth)
        return found
    }

    private func row(_ folder: Folder?, depth: Int) -> some View {
        let isCurrent = folder?.id == current
        return Button {
            switch item {
            case .folder(let moved): library.change(in: window) { [to = folder?.id] in try $0.moveFolder(id: moved.id, parent: to) }
            case .entry(let moved):
                guard let folder else { return }
                library.change(in: window) { try $0.moveEntry(id: moved.id, folder: folder.id) }
            }
            dismiss()
        } label: {
            HStack {
                if let folder {
                    FolderRow(folder: folder)
                } else {
                    Label("Library", systemImage: "books.vertical.fill").font(.headline)
                    Spacer(minLength: 0)
                }
                if isCurrent { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .padding(.leading, CGFloat(depth) * 20)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(isCurrent)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}
