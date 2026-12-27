import KoroBindings
import SwiftUI
import os

/// The state of an open reader: a whole book, or one entry.
@Observable
final class ReaderModel {
    struct NoteText: Identifiable {
        let id = UUID()
        let label: String
        let text: String
    }

    private(set) var shown: ShownText?
    private(set) var jump = ReaderTextView.Jump()
    private(set) var chapter: ReadingChapter?
    /// In the text, as ranges of it.
    private(set) var notes: [NSRange] = []
    private(set) var entry: Entry?
    private(set) var isGone = false
    /// Why the text could not be opened.
    private(set) var failure: String?
    /// Where the user was before they followed a link.
    private(set) var origin: Int?
    /// The text of a note reference the user tapped.
    var note: NoteText?
    /// Another text a link leads to, such as a chapter outside the flow of its book.
    var onward: Opening?

    @ObservationIgnored private let opening: Opening
    @ObservationIgnored private let library: LibraryModel
    @ObservationIgnored private let window: WindowModel
    /// Makes the text with its styles.
    @ObservationIgnored private let build: Build
    @ObservationIgnored private var images: [String: String] = [:]
    /// The place at the reading line, or the one that was chosen last.
    @ObservationIgnored private var offset = 0
    @ObservationIgnored private var style = ReaderStyle()
    /// The refresh asked for last: an earlier one that takes longer shows nothing.
    @ObservationIgnored private var refreshes = 0
    /// As `refreshes`, for the notes.
    @ObservationIgnored private var noteLoads = 0
    @ObservationIgnored private var isOpening = false
    /// The text that is made now.
    @ObservationIgnored private var making: Task<Void, Never>?
    @ObservationIgnored private var isFollowing = false

    typealias Build = @Sendable (ReadingText, [String: String], ReaderStyle) -> ShownText

    init(
        _ opening: Opening, library: LibraryModel, window: WindowModel,
        build: @escaping Build = { ShownText($0, images: $1, style: $2) }
    ) {
        self.opening = opening
        self.library = library
        self.window = window
        self.build = build
    }

    private nonisolated struct Loaded: Sendable {
        var text: ReadingText
        var images: [String: String]
        var entry: Entry?
        var folder: Folder
    }

    func open(style: ReaderStyle) async {
        self.style = style
        guard !isOpening, shown == nil else { return }
        isOpening = true
        defer { isOpening = false }
        failure = nil
        let started = ContinuousClock.now
        do {
            // After the changes before: the last one can be the place of this text.
            let loaded = try await library.inOrder { [id = opening.id, isBook = opening.isBook] core in
                if isBook {
                    let folder = try core.folder(id: id)
                    return Loaded(text: try core.bookText(book: id), images: try core.resources(book: id), folder: folder)
                }
                let entry = try core.entry(id: id)
                try core.setLastEntry(id: id)
                return Loaded(
                    text: try core.entryText(id: id), images: try core.resources(book: entry.folder), entry: entry,
                    folder: try core.folder(id: entry.folder))
            }
            images = loaded.images
            entry = loaded.entry
            let text = await make(loaded.text)
            switch opening.place {
            case .saved:
                let place = loaded.folder.readingPlace
                offset = opening.isBook
                    ? place.flatMap { text.offset(entry: $0.entry, $0.offset) } ?? 0 : Int(loaded.entry?.place ?? 0)
            case .chapter(let id): offset = text.offset(entry: id, 0) ?? 0
            case .section(let id, let anchor):
                let place = try await library.ask { try $0.anchorOffset(id: id, anchor: anchor) }
                offset = text.offset(entry: id, place) ?? 0
            case .offset(let id, let place), .link(let id, let place): offset = text.offset(entry: id, place) ?? 0
            }
            show(text)
            if case .offset = opening.place { save() }
            // The user can have chosen another style while the place was looked up.
            await restyle(self.style)
        } catch LibraryError.EntryDeleted, LibraryError.FolderDeleted {
            isGone = true
            return
        } catch {
            failure = error.text
            return
        }
        let time = ContinuousClock.now - started
        logger.notice("opened \(self.shown?.attributed.length ?? 0) characters in \(time, privacy: .public)")
        await loadNotes()
        // It can have changed while its text was made.
        await refreshEntry()
    }

    /// In the style the user wants when it is done: they can choose another one meanwhile.
    private func make(_ text: ReadingText) async -> ShownText {
        while true {
            let (images, style, build) = (images, style, build)
            // It cannot fail.
            let made = try! await blocking { build(text, images, style) }
            if style == self.style { return made }
        }
    }

    private func show(_ text: ShownText) {
        chapter = text.chapter(at: offset)
        jump = ReaderTextView.Jump(number: jump.number + 1, offset: offset)
        shown = text
    }

    /// Runs `work`, which makes a text and shows it, after the one that is made now: a large one takes much memory, and what
    /// is shown must be known before the next one is made.
    private func inTurn(_ work: @escaping () async -> Void) async {
        while let making { await making.value }
        let task = Task {
            await work()
            making = nil
        }
        making = task
        await task.value
    }

    /// Of several styles chosen quickly only the last one is made: the others find it shown.
    func restyle(_ style: ReaderStyle) async {
        self.style = style
        await inTurn { [self] in
            // Without a text yet, the one that is being made takes it.
            guard let shown, shown.style != self.style else { return }
            show(await make(shown.source))
        }
    }

    /// The entry changed: it is gone, or has another title, text or formatting. After an error everything stays as it is shown.
    func refreshEntry() async {
        guard entry != nil, shown != nil else { return }
        refreshes += 1
        let number = refreshes
        await latest({ number == self.refreshes }) { [self] in
            guard let entry, let shown else { return }
            let found = try await library.find { try $0.entry(id: entry.id) }
            guard number == refreshes else { return }
            guard let now = found else {
                isGone = true
                return
            }
            let isSame = now.sourceHash == entry.sourceHash && now.title == entry.title
            guard !isSame, let old = shown.source.chapters.first?.text else {
                self.entry = now
                return
            }
            let place = UInt32(max(0, offset))
            let loaded = try await library.find { core in
                (try core.entryText(id: entry.id), try core.currentOffset(id: entry.id, offset: place, madeIn: old))
            }
            guard let (source, moved) = loaded else { return }
            await inTurn { [self] in
                guard number == refreshes else { return }
                let text = await make(source)
                guard number == refreshes else { return }
                offset = Int(moved ?? 0)
                // Only with its text: after a failed read the next change must find that the text is an old one.
                self.entry = now
                show(text)
            }
        }
        // Those read meanwhile were for the text before.
        await loadNotes()
    }

    /// After an error those that are shown stay.
    func loadNotes() async {
        guard shown != nil else { return }
        noteLoads += 1
        let number = noteLoads
        await latest({ number == self.noteLoads }) { [self] in
            let all = try await library.ask { [id = opening.id, isBook = opening.isBook] core in
                try isBook ? core.folderNotes(folder: id) : core.notes(entry: id)
            }
            // One that was asked for later knows more, and may have come already.
            guard number == noteLoads, let shown else { return }
            let chapters = Dictionary(shown.source.chapters.map { ($0.entry, $0) }, uniquingKeysWith: { first, _ in first })
            notes = all.compactMap { note in
                // A chapter that cannot be read has notes with places, and no text to underline.
                guard let chapter = chapters[note.entry], chapter.text != nil, let range = note.range,
                    range.end <= chapter.end - chapter.start
                else { return nil }
                return NSRange(location: Int(chapter.start + range.start), length: Int(range.end - range.start))
            }
        }
    }

    /// As `attempt`, for a read that another one can overtake: then its error is of no interest any more either.
    private func latest(_ isLatest: () -> Bool, _ work: () async throws -> Void) async {
        await library.attempt(in: window) {
            do { try await work() } catch { if isLatest() { throw error } }
        }
    }

    // MARK: - What the user does

    /// The user read to an offset.
    func read(to offset: Int) {
        self.offset = offset
        chapter = shown?.chapter(at: offset)
        save()
    }

    /// Follows a link in this text. It can be an accident, so the place is saved only once the user reads on, and there is a
    /// way back.
    private func follow(entry: String, _ place: UInt32) -> Bool {
        let before = offset
        guard go(entry: entry, place, saves: false) else { return false }
        origin = before
        return true
    }

    func goBack() {
        guard let origin else { return }
        go(to: origin, saves: true)
    }

    /// The user chose a place. The start of a chapter is saved only once they read on.
    func go(to offset: Int, saves: Bool) {
        self.offset = offset
        chapter = shown?.chapter(at: offset)
        origin = nil
        jump = ReaderTextView.Jump(number: jump.number + 1, offset: offset)
        if saves { save() }
    }

    /// Says whether the entry is in this text.
    @discardableResult
    func go(entry: String, _ place: UInt32, saves: Bool) -> Bool {
        guard let offset = shown?.offset(entry: entry, place) else { return false }
        go(to: offset, saves: saves)
        return true
    }

    private func save() {
        guard let chapter, let text = chapter.text else { return }
        let place = UInt32(max(0, min(offset - Int(chapter.start), Int(chapter.end - chapter.start))))
        library.change(in: window) { try $0.saveReadingPlace(id: chapter.entry, offset: place, text: text) }
    }

    func addNote(_ range: NSRange) {
        guard let chapter = shown?.chapter(at: range.location), let text = chapter.text else { return }
        let start = UInt32(range.location) - chapter.start
        let new = NewNote(
            entry: chapter.entry, text: text, startOffset: start, endOffset: start + UInt32(range.length), comment: "")
        library.change(in: window) { _ = try $0.addNote(new: new) }
    }

    /// Follows a link or a note reference. Any other place does nothing until there is sound. A second tap waits for nothing:
    /// it would take the place the first one leads to for the one the user came from.
    func tap(_ offset: Int, openURL: OpenURLAction) async {
        guard !isFollowing else { return }
        isFollowing = true
        defer { isFollowing = false }
        guard let chapter = shown?.chapter(at: offset), offset < Int(chapter.end) else { return }
        let place = UInt32(offset) - chapter.start
        await library.attempt(in: window) {
            switch try await library.find({ try $0.targetAt(id: chapter.entry, offset: place) }) ?? nil {
            case .url(let address)?:
                // A book is someone else's: only what a browser or a mail program opens.
                if let url = URL(string: address), ["http", "https", "mailto"].contains(url.scheme?.lowercased()) {
                    openURL(url)
                }
            case .place(let place)?:
                guard !follow(entry: place.entry, place.offset) else { return }
                // From the flow of the book to a chapter outside it, or back.
                if let entry = try await library.find({ try $0.entry(id: place.entry) }) {
                    let folder = library.folder(entry.folder)
                    onward = .entry(entry, in: folder, at: .link(entry: entry.id, place.offset))
                }
            case .note(let label, let text)?: note = NoteText(label: label, text: text)
            case nil: break
            }
        }
    }
}

struct ReaderScreen: View {
    let opening: Opening
    let open: (Opening) -> Void
    @Environment(LibraryModel.self) private var library
    @Environment(WindowModel.self) private var window
    @State private var model: ReaderModel?

    var body: some View {
        Group {
            if let model { Reader(opening: opening, model: model, open: open) } else { Color.clear }
        }
        .onAppear { if model == nil { model = ReaderModel(opening, library: library, window: window) } }
    }
}

private struct Reader: View {
    let opening: Opening
    @Bindable var model: ReaderModel
    let open: (Opening) -> Void
    @Environment(LibraryModel.self) private var library
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @AppStorage("readerStyle") private var style = ReaderStyle()
    @State private var scroll = ReaderScroll()
    @State private var showsStyle = false
    /// What the text view shows, for the tests.
    @State private var probe = ""
    @State private var showsChapters = false
    @State private var showsNotes = false
    @State private var edited: EntryEditor.Subject?

    var body: some View {
        Group {
            if let shown = model.shown {
                if shown.attributed.length == 0 {
                    ContentUnavailableView("There Is No Text Here", systemImage: "text.page")
                } else {
                    ReaderTextView(
                        text: shown, notes: model.notes, jump: model.jump, scroll: scroll,
                        onTap: { offset in Task { await model.tap(offset, openURL: openURL) } },
                        onRead: model.read, onAddNote: model.addNote, onProbe: { probe = $0 }
                    )
                    .ignoresSafeArea()
                    .overlay { if scroll.isNeeded { ReaderScrollBar(scroll: scroll) } }
                }
            } else if let failure = model.failure {
                ContentUnavailableView {
                    Label("This Cannot Be Opened", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Try Again") { Task { await model.open(style: style) } }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(model.chapter?.title ?? "")
        .inlineTitle()
        .toolbar { toolbar }
        // Not a `task`: another screen on top would cancel it, and the text would stay without its notes.
        .onAppear { if model.shown == nil { Task { await model.open(style: style) } } }
        .onChange(of: library.entryRevision) { Task { await model.refreshEntry() } }
        .onChange(of: library.noteRevision) { Task { await model.loadNotes() } }
        .onChange(of: model.onward) {
            guard let onward = model.onward else { return }
            model.onward = nil
            open(onward)
        }
        .overlay(alignment: .bottom) {
            if model.origin != nil {
                Button("Back to Where You Were", systemImage: "arrow.uturn.backward") { model.goBack() }
                    .buttonStyle(.glass)
                    .padding()
            }
        }
        .overlay(alignment: .bottomLeading) {
            if ReaderTextView.isTested {
                Text(probe).font(.system(size: 1)).opacity(0.02).accessibilityIdentifier("probe")
            }
        }
        .onChange(of: style) { Task { await model.restyle(style) } }
        .onChange(of: model.isGone && !window.isWriting) { _, leaves in if leaves { dismiss() } }
        .sheet(item: $model.note) { NoteTextSheet(note: $0) }
        .sheet(isPresented: $showsChapters) { chapters }
        .sheet(isPresented: $showsNotes) { notes }
        .sheet(item: $edited) { EntryEditor(subject: $0) }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if opening.isBook { Button("Chapters", systemImage: "list.bullet") { showsChapters = true } }
            Button("Notes", systemImage: "note.text") { showsNotes = true }
            Button("Text Style", systemImage: "textformat.size") { showsStyle = true }
                .popover(isPresented: $showsStyle) {
                    ReaderStylePicker(style: $style).presentationCompactAdaptation(.popover)
                }
            if let entry = model.entry, !entry.isReadOnly {
                Button("Edit", systemImage: "pencil") {
                    Task {
                        await library.attempt(in: window) {
                            let text = try await library.ask { try $0.markdown(id: entry.id) }
                            edited = .entry(entry, markdown: text)
                        }
                    }
                }
            }
        }
    }

    private var chapters: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                List(model.shown?.source.chapters ?? [], id: \.entry) { chapter in
                    Button {
                        model.go(entry: chapter.entry, 0, saves: false)
                        showsChapters = false
                    } label: {
                        HStack {
                            Text(chapter.title)
                            Spacer(minLength: 0)
                            if chapter.entry == model.chapter?.entry { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
                .onAppear { scroll.scrollTo(model.chapter?.entry, anchor: .center) }
            }
            .editorSize()
            .navigationTitle("Chapters")
            .inlineTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { showsChapters = false } } }
        }
    }

    /// Those of the whole book, also in a chapter that is read on its own.
    private var notesScope: NotesScreen.Scope {
        let folder = library.folder(opening.isBook ? opening.id : model.entry?.folder)
        guard let folder, folder.kind == .book else { return .entry(opening.id) }
        return .book(folder.id, current: model.chapter?.entry)
    }

    private var notes: some View {
        NavigationStack {
            NotesScreen(scope: notesScope) {
                // One without a place leads to its chapter. A chapter outside the flow of the book is another text.
                let isHere =
                    switch $0.place {
                    case .offset(let entry, let place): model.go(entry: entry, place, saves: true)
                    case .chapter(let entry): model.go(entry: entry, 0, saves: false)
                    // An entry whose note has no place stays where it is.
                    case .saved: true
                    default: false
                    }
                if !isHere { model.onward = $0 }
                showsNotes = false
            }
            .editorSize()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { showsNotes = false } } }
        }
    }
}

private struct NoteTextSheet: View {
    let note: ReaderModel.NoteText
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(note.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding()
            }
            .editorSize(width: 420, height: 260)
            .navigationTitle(note.label)
            .inlineTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

nonisolated let logger = Logger(subsystem: "ghotriw.Koro", category: "app")
