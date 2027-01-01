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
    /// The one the text is, or is a part of. Of a chapter that is read on its own it is known once that is open.
    private(set) var book: String?
    private(set) var isGone = false
    /// Why the text could not be opened.
    private(set) var failure: String?
    /// The word that is spoken, or where the sound rests.
    private(set) var word: NSRange?
    /// Where the text goes with the sound; none when it does not.
    private(set) var follow: NSRange?
    /// Dismissing the way back leaves the player at the start of the link chain.
    private var playerOrigin: Int?
    /// Where the return button leads.
    private(set) var origin: Int?
    /// The text of a note reference the user tapped.
    var note: NoteText?
    /// Another text a link leads to, such as a chapter outside the flow of its book.
    var onward: Opening?

    /// The player as this text shows it.
    let playback: ReaderPlayback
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
    /// The player knows this reader. It needs a place for that, and a chapter that cannot be read has none.
    @ObservationIgnored private var isRegistered = false
    /// The player had the text go along when it was heard of last.
    @ObservationIgnored private var wentAlong = false
    /// The last place the player sent the text to.
    @ObservationIgnored private var move: UInt64 = 0

    typealias Build = @Sendable (ReadingText, [String: String], ReaderStyle) -> ShownText

    init(
        _ opening: Opening, library: LibraryModel, window: WindowModel,
        build: @escaping Build = { ShownText($0, images: $1, style: $2) }
    ) {
        self.opening = opening
        book = opening.isBook ? opening.id : nil
        self.library = library
        self.window = window
        self.build = build
        playback = library.player.reader()
        playback.changed = { [weak self] in self?.soundMoved() }
    }

    func open(style: ReaderStyle) async {
        self.style = style
        guard !isOpening, shown == nil else { return }
        isOpening = true
        defer { isOpening = false }
        failure = nil
        let started = ContinuousClock.now
        do {
            // After all before it: the last thing can be the place of this text.
            let loaded = try await library.inOrderWithPlayer { [opening] core in
                opening.isBook
                    ? try core.openBook(id: opening.id, place: opening.asked)
                    : try core.openEntry(id: opening.id, place: opening.asked)
            }
            images = loaded.images
            entry = loaded.entry
            book = loaded.book
            let text = await make(loaded.text)
            var place = loaded.place
            var isChosen = false
            switch opening.place {
            case .link(let id, let offset): place = ReadingPlace(entry: id, offset: offset)
            case .offset(let id, let chosen, let made):
                isChosen = text.has(made, for: id)
                place = ReadingPlace(entry: id, offset: isChosen ? chosen : 0)
            case .saved, .chapter, .section: break
            }
            offset = place.flatMap { text.offset(entry: $0.entry, $0.offset) } ?? 0
            show(text)
            tellOpened(isChosen: opening.place != .saved)
            if isChosen { tell { .placeChosen($0) } }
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
            let made = await blocking { build(text, images, style) }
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
            guard let loaded = try await library.find({ try $0.reopenEntry(id: entry.id, offset: place, madeIn: old) })
            else { return }
            await inTurn { [self] in
                guard number == refreshes else { return }
                let text = await make(loaded.text)
                guard number == refreshes else { return }
                offset = Int(loaded.place?.offset ?? 0)
                // Only with its text: after a failed read the next change must find that the text is an old one.
                self.entry = loaded.entry
                show(text)
                // The places of the player are in the text before.
                tellOpened(isChosen: false)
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
            let scope: NotesScope = opening.isBook ? .book(opening.id) : .entry(opening.id)
            let sections = try await library.ask { try $0.notes(scope: scope) }
            // One that was asked for later knows more, and may have come already.
            guard number == noteLoads, let shown else { return }
            let chapters = Dictionary(shown.source.chapters.map { ($0.entry, $0) }, uniquingKeysWith: { first, _ in first })
            notes = sections.flatMap(\.notes).compactMap { note in
                // Not in a chapter that cannot be read, nor in the text as it was before an edit.
                guard let chapter = chapters[note.entry], chapter.text == note.text, let range = note.range else { return nil }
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
        tell { .readTo($0) }
    }

    /// Follows a link in this text. It can be an accident, so it is no reading until the user reads on, and there is a way
    /// back.
    private func follow(entry: String, _ place: UInt32) async -> Bool {
        // The player knows whether the user has read on since the link before. If not, the way back is still that one's.
        playback.tellPlace()
        await library.player.settle()
        guard let offset = shown?.offset(entry: entry, place) else { return false }
        let away = playback.status?.isAway == true
        if !away { playerOrigin = self.offset }
        let first = away ? origin : nil
        let before = first ?? self.offset
        go(to: offset)
        playback.send(.linkFollowed)
        origin = before
        return true
    }

    func dismissReturn() {
        origin = nil
    }

    func goBack() {
        guard let origin else { return }
        playback.tellPlace()
        go(to: origin)
        self.origin = nil
        tell { origin == playerOrigin ? .wentBack($0) : .returnedToLink($0) }
    }

    private func go(to offset: Int) {
        self.offset = offset
        chapter = shown?.chapter(at: offset)
        jump = ReaderTextView.Jump(number: jump.number + 1, offset: offset)
    }

    /// The user chose a place, such as a note, or a chapter (`isChapter`), which is no reading until they read on. Says
    /// whether the entry is in this text.
    @discardableResult
    func choose(entry: String, _ place: UInt32, isChapter: Bool) -> Bool {
        guard let offset = shown?.offset(entry: entry, place) else { return false }
        go(to: offset)
        tell { isChapter ? .chapterOpened($0) : .placeChosen($0) }
        if let before = origin {
            Task {
                await library.player.settle()
                // While the sound plays the player still has the place before the link, and the way back stays.
                if playback.status?.isAway != true, origin == before { origin = nil }
            }
        }
        return true
    }

    /// As `choose`, for the place of a note. The text can have been edited since: then it leads to its chapter.
    @discardableResult
    func choose(entry: String, _ place: UInt32, in made: TextIdentity) -> Bool {
        let isHere = shown?.has(made, for: entry) == true
        return choose(entry: entry, isHere ? place : 0, isChapter: !isHere)
    }

    // MARK: - The player

    /// The place in its chapter; none in one that cannot be read.
    private func place(_ offset: Int) -> TextPlace? {
        guard let chapter = shown?.chapter(at: offset), let text = chapter.text else { return nil }
        let inside = max(0, min(offset - Int(chapter.start), Int(chapter.end - chapter.start)))
        return TextPlace(entry: chapter.entry, offset: UInt32(inside), text: text)
    }

    private func tell(_ event: (TextPlace) -> ReaderEvent) {
        guard let place = place(offset) else { return }
        register(at: place)
        playback.send(event(place))
    }

    private func tellOpened(isChosen: Bool) {
        guard let place = place(offset) else { return }
        tellOpened(at: place, isChosen: isChosen)
    }

    private func tellOpened(at place: TextPlace, isChosen: Bool) {
        isRegistered = true
        playback.send(.opened(book: opening.isBook ? opening.id : nil, place: place, isChosen: isChosen))
    }

    /// When the text opened on a chapter that cannot be read. The user is not where they were, so the place is a chosen one.
    private func register(at place: TextPlace) {
        if !isRegistered { tellOpened(at: place, isChosen: true) }
    }

    /// It has something else to show.
    private func soundMoved() {
        guard let shown, let status = playback.status else { return }
        /// The chapter, if it is here and in the text that the player means.
        func chapter(_ entry: String, _ text: TextIdentity) -> ReadingChapter? {
            shown.source.chapters.first { $0.entry == entry && $0.text == text }
        }
        func range(_ word: SpokenWord) -> NSRange? {
            chapter(word.entry, word.text).map {
                NSRange(location: Int($0.start + word.start), length: Int(word.end - word.start))
            }
        }
        if let go = playback.go, go.number != move {
            move = go.number
            if let chapter = chapter(go.place.entry, go.place.text) {
                self.go(to: Int(chapter.start) + min(Int(go.place.offset), Int(chapter.end - chapter.start)))
                if !status.isAway { origin = nil }
            }
        }
        // The player took the text along from where a link led, by a word or another chapter: there is nothing to go back to.
        // Before it says so the user can still come back: it asks first, or a tap was on no word.
        let goesAlong = status.follows && !status.isAway
        if goesAlong, !wentAlong { origin = nil }
        wentAlong = goesAlong
        let spoken = library.player.word.flatMap(range)
        if spoken != word { word = spoken }
        let target = playback.along.flatMap(range)
        guard target != follow else { return }
        follow = target
        guard let target else { return }
        offset = target.location
        let current = shown.chapter(at: offset)
        if current?.entry != self.chapter?.entry { self.chapter = current }
    }

    /// The chapter that the player bar controls, as it is shown.
    var playedChapter: ReadingChapter? {
        let entry = playback.status?.entry
        return shown?.source.chapters.first { $0.entry == entry }
    }

    func addNote(_ range: NSRange) {
        guard let chapter = shown?.chapter(at: range.location), let text = chapter.text else { return }
        let start = UInt32(range.location) - chapter.start
        let new = NewNote(
            entry: chapter.entry, text: text, startOffset: start, endOffset: start + UInt32(range.length), comment: "")
        library.change(in: window) { _ = try $0.addNote(new: new) }
    }

    /// Follows a link or a note reference, or plays from the word there. A second tap waits for nothing: it would take the
    /// place the first one leads to for the one the user came from.
    func tap(_ offset: Int, openURL: OpenURLAction) async {
        guard !isFollowing else { return }
        isFollowing = true
        defer { isFollowing = false }
        guard let chapter = shown?.chapter(at: offset), offset < Int(chapter.end) else { return }
        let place = UInt32(offset) - chapter.start
        await library.attempt(in: window) {
            switch try await library.find({ try $0.targetAt(id: chapter.entry, offset: place) }) ?? nil {
            case .url(let address)?:
                if let url = URL(string: address) { openURL(url) }
            case .place(let place)?:
                guard await !follow(entry: place.entry, place.offset) else { return }
                // From the flow of the book to a chapter outside it, or back.
                if let entry = try await library.find({ try $0.entry(id: place.entry) }) {
                    onward = .entry(entry, at: .link(entry: entry.id, place.offset))
                }
            case .note(let label, let text)?: note = NoteText(label: label, text: text)
            case nil:
                // What was just scrolled to would come after the word, and be taken for the place.
                playback.tellPlace()
                guard let text = chapter.text else { return }
                let word = TextPlace(entry: chapter.entry, offset: place, text: text)
                register(at: word)
                playback.send(.wordTapped(word))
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
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @AppStorage("readerStyle") private var style = ReaderStyle()
    @State private var scroll = ReaderScroll()
    @State private var resolvedStyle: ReaderStyle?
    @State private var draft = ReaderStyleDraft(ReaderStyle())

    private struct StylePreview: Identifiable {
        let id = UUID()
        let sample: String
    }

    @State private var preview: StylePreview?

    private var activeStyle: ReaderStyle {
        if let resolvedStyle { return resolvedStyle }
        var result = style
        result.family = .standard
        return result
    }

    /// What the text view shows, for the tests.
    @State private var probe = ""
    @State private var showsChapters = false
    @State private var showsNotes = false
    @State private var edited: EntryEditor.Subject?
    @State private var showsAudio = false

    var body: some View {
        ZStack {
            if let model {
                reader(model)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .koroPage()
        .navigationTitle(model?.chapter?.title ?? opening.initialTitle)
        .inlineTitle()
        .toolbar { toolbar }
        .onAppear {
            if model == nil { model = ReaderModel(opening, library: library, window: window) }
        }
        .task(id: style) {
            var requested = style
            if !(await requested.family.prepare()) {
                // The picker may have finished preparing this font while the reader was waiting.
                guard resolvedStyle != requested else { return }
                requested.family = .standard
            }
            guard !Task.isCancelled else { return }
            resolvedStyle = requested
        }
        .sheet(item: $edited) { EntryEditor(subject: $0) }
        .sheet(isPresented: $showsAudio) {
            if let entry = model?.entry, let work = library.work { EntryAudioSheet(id: entry.id, work: work) }
        }
    }

    private func reader(_ model: ReaderModel) -> some View {
        @Bindable var model = model
        return Group {
            if let shown = model.shown {
                if shown.attributed.length == 0 {
                    ContentUnavailableView("There Is No Text Here", systemImage: "text.page")
                } else {
                    SpokenText(model: model, text: shown, scroll: scroll) { probe = $0 }
                        .background(Color(shown.paint.page))
                }
            } else if let failure = model.failure {
                ContentUnavailableView {
                    Label("This Cannot Be Opened", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Try Again") { Task { await model.open(style: activeStyle) } }.koroActionText()
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // Not a `task`: another screen on top would cancel it, and the text would stay without its notes.
        .onAppear {
            if model.shown == nil { Task { await model.open(style: activeStyle) } } else { model.playback.send(.shown) }
            window.reader = model.playback
            model.playback.tellPlace = { [scroll] in scroll.tell?() }
        }
        .onDisappear { if window.reader === model.playback { window.reader = nil } }
        .onChange(of: library.entryRevision) { Task { await model.refreshEntry() } }
        .onChange(of: library.noteRevision) { Task { await model.loadNotes() } }
        .onChange(of: model.onward) {
            guard let onward = model.onward else { return }
            model.onward = nil
            open(onward)
        }
        .overlay(alignment: .bottomLeading) {
            if ReaderTextView.isTested {
                Text(probe).font(.system(size: 1)).opacity(0.02).accessibilityIdentifier("probe")
            }
        }
        .onChange(of: activeStyle) { Task { await model.restyle(activeStyle) } }
        .onChange(of: model.isGone && !window.isWriting) { _, leaves in if leaves { dismiss() } }
        .sheet(item: $model.note) { NoteTextSheet(note: $0) }
        .sheet(isPresented: $showsChapters) { chapters(model) }
        .sheet(isPresented: $showsNotes) { notes(model) }
    }

    @ViewBuilder private var entryActions: some View {
        // The chapters of a whole book have theirs on its own screen.
        if model?.entry != nil, library.work != nil {
            Button("Audio", systemImage: "waveform") { showsAudio = true }
        }
        if let entry = model?.entry, !entry.isReadOnly {
            Button("Edit", systemImage: "pencil") {
                Task {
                    await library.attempt(in: window) {
                        let now = try await library.ask { try $0.entryForEditing(id: entry.id) }
                        edited = .entry(entry, now)
                    }
                }
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button("Notes", systemImage: "note.text") { showsNotes = true }
                .disabled(model?.shown == nil)
            #if os(macOS)
            entryActions
            #endif
            Menu("More", systemImage: "ellipsis") {
                #if os(iOS)
                entryActions
                #endif
                if opening.isBook {
                    Button("Contents", systemImage: "list.bullet") { showsChapters = true }
                        .disabled(model?.shown == nil)
                }
                Button("Reading Style", systemImage: "textformat.size") {
                    draft = ReaderStyleDraft(style)
                    preview = StylePreview(sample: scroll.styleSample())
                }
            }
            .sheet(item: $preview, onDismiss: {
                if let ready = draft.preparedStyle(for: style) { resolvedStyle = ready }
                if let changed = draft.preference { style = changed }
            }) { preview in
                ReaderStylePicker(style: $draft.value, sample: preview.sample, prepared: $draft.prepared) {
                    draft.cancel()
                }
                    #if os(macOS)
                    .frame(width: 460, height: 540)
                    #else
                    .presentationDetents([.large])
                    #endif
            }
        }
    }

    private func chapters(_ model: ReaderModel) -> some View {
        NavigationStack {
            ScrollViewReader { scroll in
                List(model.shown?.source.chapters ?? [], id: \.entry) { chapter in
                    Button {
                        model.choose(entry: chapter.entry, 0, isChapter: true)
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
                .koroControls()
                .onAppear { scroll.scrollTo(model.chapter?.entry, anchor: .center) }
            }
            .editorSize()
            .navigationTitle("Contents")
            .inlineTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { showsChapters = false } } }
        }
    }

    /// Those of the whole book, also in a chapter that is read on its own.
    private func notesScope(_ model: ReaderModel) -> NotesScreen.Scope {
        model.book.map { .book($0, current: model.chapter?.entry) } ?? .entry(opening.id)
    }

    private func notes(_ model: ReaderModel) -> some View {
        NavigationStack {
            NotesScreen(scope: notesScope(model)) {
                // One without a place leads to its chapter. A chapter outside the flow of the book is another text.
                let isHere =
                    switch $0.place {
                    case .offset(let entry, let place, let made): model.choose(entry: entry, place, in: made)
                    case .chapter(let entry): model.choose(entry: entry, 0, isChapter: true)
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

/// Apart from the reader: the word changes several times a second.
private struct SpokenText: View {
    let model: ReaderModel
    let text: ShownText
    let scroll: ReaderScroll
    let onProbe: (String) -> Void
    @Environment(\.openURL) private var openURL

    @Environment(LibraryModel.self) private var library
    @State private var barHeight: CGFloat = 0
    @State private var bannerHeight: CGFloat = 0

    @ViewBuilder private var bar: some View {
        if model.playback.status != nil {
            PlayerBar(playback: model.playback, chapter: model.playedChapter, press: model.playback.press)
        }
    }

    @ViewBuilder private var banner: some View {
        if model.playback.status?.controlsSound == true { PlayerBanner(held: library.player.held) }
    }

    private var overlays: some View {
        ZStack(alignment: .bottom) {
            if scroll.isNeeded { ReaderScrollBar(scroll: scroll) }
            VStack(spacing: 12) {
                PreparingSpeech(isShown: model.playback.status?.controlsSound == true && library.player.held.preparesSpeech)
                if model.origin != nil {
                    HStack {
                        Button("Back to Where You Were", systemImage: "arrow.uturn.backward") { model.goBack() }
                        Button("Dismiss", systemImage: "xmark") { model.dismissReturn() }
                            .labelStyle(.iconOnly)
                            .buttonBorderShape(.circle)
                    }
                    .buttonStyle(.glass)
                    .padding(.horizontal)
                }
            }
            .padding(.bottom, 12)
        }
    }

    var body: some View {
        let reader = ReaderTextView(
            text: text, notes: model.notes, word: model.word, follow: model.follow, jump: model.jump, scroll: scroll,
            onTap: { offset in Task { await model.tap(offset, openURL: openURL) } },
            onRead: model.read, onAddNote: model.addNote, onProbe: onProbe
        )
        #if os(iOS)
            GeometryReader { geometry in
                reader.environment(\.readerInsets, geometry.safeAreaInsets)
                    .ignoresSafeArea()
            }
            .overlay(alignment: .bottom) { overlays }
            .safeAreaInset(edge: .bottom, spacing: 0) { banner }
            .safeAreaBar(edge: .bottom, spacing: 0) { bar }
            .scrollEdgeEffectStyle(.hard, for: .bottom)
        #else
            reader.withPlayer(bannerHeight: bannerHeight) {
                bar.frame(maxWidth: .infinity)
                    .environment(library.player)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { barHeight = $0 }
            }
            .ignoresSafeArea(edges: [.top, .horizontal])
            .overlay(alignment: .bottom) {
                VStack(spacing: 0) {
                    overlays
                    VStack(spacing: 0) { banner }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bannerHeight = $0 }
                }
                .padding(.bottom, barHeight)
            }
        #endif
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
