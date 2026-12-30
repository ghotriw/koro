import KoroBindings
import SwiftUI
import UniformTypeIdentifiers

/// Where the user can go from the library.
enum Route: Hashable {
    case folder(String)
    case reader(Opening)
    case notes
    /// The audio of a book.
    case audio(String)
}

/// A text to read, and where it opens.
struct Opening: Hashable {
    enum Place: Hashable {
        /// Where the user left it.
        case saved
        /// The start of a chapter. It is saved only once the user reads on.
        case chapter(String)
        /// A section the contents name inside a chapter. It is saved as the start of a chapter is.
        case section(entry: String, anchor: String)
        /// A place the user chose, such as a note, in the text it was read in. In another text it means nothing any more, and
        /// leads to the start of the chapter.
        case offset(entry: String, UInt32, in: TextIdentity)
        /// Where a link of another text leads. It is saved only once the user reads on.
        case link(entry: String, UInt32)
    }

    /// The folder of a book, or one entry.
    var id: String
    var isBook: Bool
    var place = Place.saved
    var initialTitle = ""

    /// The reader of an entry: of its whole book, when it is a part of it.
    static func entry(_ entry: Entry, at place: Place = .saved) -> Opening {
        Opening(
            id: entry.readsInBook ? entry.folder : entry.id, isBook: entry.readsInBook,
            place: place, initialTitle: entry.title
        )
    }

    /// What the core is asked for. A place that is known already is not looked up.
    nonisolated var asked: OpeningPlace {
        switch place {
        case .saved, .offset, .link: .saved
        case .chapter(let entry): .chapter(entry: entry, anchor: nil)
        case .section(let entry, let anchor): .chapter(entry: entry, anchor: anchor)
        }
    }
}

/// What belongs to one window.
@Observable
final class WindowModel {
    /// What it tells the user: why something they did here failed, or what an import left out.
    var problem: String?
    /// The user has written something here that is not saved. A screen whose text or folder was deleted elsewhere then stays,
    /// since its editor would close with it.
    var isWriting = false
    /// The text that is in front.
    var reader: ReaderPlayback?
}

struct LibraryWindow: View {
    @Environment(LibraryModel.self) private var library
    @Environment(\.appearsActive) private var isActive
    @State private var window = WindowModel()
    @State private var path: [Route] = []

    var body: some View {
        NavigationStack(path: $path) {
            FolderScreen(id: nil, open: { path.append($0) })
                .navigationDestination(for: Route.self) { route in
                    switch route {
                    case .folder(let id):
                        if library.folder(id)?.kind == .book {
                            BookScreen(id: id, open: { path.append($0) })
                        } else {
                            FolderScreen(id: id, open: { path.append($0) })
                        }
                    case .reader(let opening): ReaderScreen(opening: opening) { path.append(.reader($0)) }
                    case .notes: NotesScreen(scope: .all) { path.append(.reader($0)) }
                    case .audio(let book): if let work = library.work { BookAudioScreen(id: book, work: work) }
                    }
                }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if let importing = library.importing { ImportBanner(importing: importing, cancel: library.cancelImport) }
                MiniPlayer(shown: window.reader?.status?.entry) { path.append(.reader($0)) }
            }
        }
        .onChange(of: library.folders.map(\.id)) { leaveDeletedFolders() }
        .onChange(of: window.isWriting) { leaveDeletedFolders() }
        // A reader whose text is gone goes back by itself, at the same moment, and its step can be the one that holds.
        .onChange(of: path) { leaveDeletedFolders() }
        .alert("Koro", isPresented: .isSet($window.problem), presenting: window.problem) { _ in
        } message: {
            Text($0)
        }
        .environment(window)
        .environment(library.player)
        .environment(library.models)
        .onAppear { library.use(window) }
        .onDisappear { library.close(window) }
        .onChange(of: isActive) { if isActive { library.use(window) } }
    }

    /// A folder that is gone takes the screens above it along.
    private func leaveDeletedFolders() {
        guard !window.isWriting else { return }
        let gone = path.firstIndex {
            switch $0 {
            case .folder(let id), .audio(let id): library.folder(id) == nil
            case .reader(let opening): opening.isBook && library.folder(opening.id) == nil
            case .notes: false
            }
        }
        if let gone { path.removeSubrange(gone...) }
    }
}

private struct ImportBanner: View {
    let importing: LibraryModel.Import
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(importing.step).font(.subheadline)
                ProgressView(value: importing.share).koroControls()
            }
            Button("Cancel", action: cancel).koroActionText()
        }
        .padding()
        .glassEffect(in: .rect(cornerRadius: 20))
        .padding()
    }
}

extension Binding where Value == Bool {
    /// Whether there is a value. Setting it to false takes the value away.
    static func isSet<T: Sendable>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding { value.wrappedValue != nil } set: { if !$0 { value.wrappedValue = nil } }
    }
}

extension View {
    @ViewBuilder func inlineTitle() -> some View {
        #if os(iOS)
            navigationBarTitleDisplayMode(.inline)
        #else
            self
        #endif
    }

    /// The size of an editor in a sheet on the Mac.
    @ViewBuilder func editorSize(width: CGFloat = 460, height: CGFloat = 480) -> some View {
        #if os(macOS)
            formStyle(.grouped).frame(width: width, height: height)
        #else
            self
        #endif
    }
}

enum Clipboard {
    static let failure = "The text could not be copied. It is still here."

    /// Says whether it was copied. What has no other copy must not be given up before that. iOS does not tell of a failure.
    @discardableResult
    static func copy(_ text: String) -> Bool {
        #if os(macOS)
            NSPasteboard.general.clearContents()
            return NSPasteboard.general.setString(text, forType: .string)
        #else
            UIPasteboard.general.string = text
            return true
        #endif
    }
}

extension UTType {
    static let markdown = UTType(filenameExtension: "md", conformingTo: .text) ?? .plainText
}
