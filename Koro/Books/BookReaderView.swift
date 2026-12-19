import BookImport
import SwiftData
import SwiftUI

/// The continuous reader of a book (docs/books-continuous-reading.md, step 3): one text view on the text of the whole
/// book, with the chrome of the current chapter around it. Storage, notes, positions and audio stay per chapter.
/// Playback is step 4: the session's word is highlighted wherever it is, and the view follows it only while the reader
/// is in the Following state (decision 8, `PlaybackFollowing`).
struct BookReaderView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(PlaybackSession.self) private var session
    @ObservedObject private var ttsService = TTSService.shared

    private let folder: Folder
    /// How the reader was entered: the book's place, a chapter's start, a named place or the session's.
    private let entryPoint: BookEntryPoint
    /// A place of the first chapter to open at (a note, a contents anchor), in that chapter's own offsets.
    private var startRange: NSRange? { entryPoint.namedRange }

    /// The current chapter (decision 6). Everything outside the text follows it; the text is never rebuilt for it.
    @State private var current: Entry
    @State private var book: BookText?
    @State private var loadFailure: String?
    /// Where the book opens, in book offsets. Worked out once, when the text has been built.
    @State private var openingOffset: Int?
    @State private var navigationRange: NSRange?
    @State private var navigationID = 0
    @State private var readingSave: Task<Void, Never>?
    /// Playback of the book: the models of the current and the session's chapter, and whether the view follows.
    @State private var playback: BookPlayback?
    /// The word of the opening chapter that audio rests at, in the chapter's own offsets, from before the session
    /// loaded it.
    @State private var listeningAtOpen: NSRange?
    /// The shown place (docs/books-plan.md, "Three coordinates"): where the reader is, in memory only. Play in a
    /// free reader starts here, which can differ from the stored reading place after reading while playback had
    /// priority. Set by the events of decision 6: the place the book opened at, a named place, previous or next
    /// chapter, and the place at the reading line after a manual scroll.
    @State private var shownPlace: BookPlace?

    @Query private var notes: [Note]
    @State private var showingNotes = false
    @State private var toast: ToastMessage?
    @State private var noteSheet: NoteSheetContent?
    @State private var sessionEntry: Entry?
    @State private var errorMessage: String?

    private enum ReaderSheet: Identifiable {
        case settings, generation

        var id: Self { self }
    }

    @State private var readerSheet: ReaderSheet?
    @State private var showingPlayerSettings = false
    @State private var showingAlignmentSheet = false
    @State private var isSharing = false
    @State private var exportItems: [URL] = []
    @State private var isExporting = false

    // Reader appearance, as in the one-entry reader.
    @Environment(\.colorScheme) private var systemScheme
    @AppStorage("readerAppearance") private var appearance: ReaderAppearance = .system
    @AppStorage("readerFontSize") private var fontSize: Double = 20
    @AppStorage("readerLineSpacing") private var lineSpacing: Double = 1.2
    @AppStorage("readerFontWeight") private var readerWeight: ReaderFontWeight = .regular
    @State private var activeFont: ReaderFontDesign = .standard
    @State private var unavailableFont: ReaderFontDesign?
    @AppStorage("readerFontDesign") private var fontDesign: ReaderFontDesign = .standard
    @AppStorage("readerBackgroundSoftness") private var backgroundSoftness = ReaderBackground.initialSoftness
    @AppStorage("readerTextOpacity") private var textOpacity: Double = 0.95
    @AppStorage("readerHighlightedTextOpacity") private var highlightedTextOpacity = 1.0
    @AppStorage("readerInvertHighlightedText") private var invertHighlightedText = false
    @AppStorage("readerHighlightColor") private var highlightColor: HighlightColor = .yellow
    @AppStorage("playerPlaybackRate") private var playbackRate: Double = 1.0
    @AppStorage("playerSkipSeconds") private var skipSeconds: Int = 10

    private var readerScheme: ColorScheme { appearance.resolve(systemScheme) }
    private var readerBackground: Color { ReaderBackground.color(for: readerScheme, softness: backgroundSoftness) }
    private var hasAudio: Bool { current.audioFileURL != nil }

    init(folder: Folder, entry: Entry, entryPoint: BookEntryPoint = .session) {
        self.folder = folder
        self.entryPoint = entryPoint
        _current = State(initialValue: entry)
        let ids = BookTextBuilder.readingOrder(of: folder).map(\.id)
        _notes = Query(filter: #Predicate<Note> { ids.contains($0.entryId) })
    }

    var body: some View {
        content
            .background(readerBackground)
            .environment(\.colorScheme, readerScheme)
            .ignoresSafeArea()
            .navigationTitle(current.title)
            .inlineTitle()
            .toolbar { toolbar }
            .alert(
                "Error",
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
            ) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .task(id: fontDesign) {
                let requested = fontDesign
                unavailableFont = nil
                let available = await requested.prepare()
                guard !Task.isCancelled else { return }
                activeFont = available ? requested : .standard
                unavailableFont = available ? nil : requested
            }
            .task(id: BookTextBuilder.key(for: folder, chapters: BookTextBuilder.readingOrder(of: folder))) {
                startPlayback()
                await loadBook()
            }
            .sheet(item: $readerSheet) { sheet in
                Group {
                    switch sheet {
                    case .settings:
                        SettingsView(
                            fontSize: $fontSize, lineSpacing: $lineSpacing, fontDesign: $fontDesign,
                            readerWeight: $readerWeight, unavailableFont: unavailableFont,
                            appearance: $appearance, backgroundSoftness: $backgroundSoftness, textOpacity: $textOpacity,
                            highlightColor: $highlightColor, highlightedTextOpacity: $highlightedTextOpacity,
                            invertHighlightedText: $invertHighlightedText)
                    case .generation:
                        GenerationSheet(
                            onCancel: { readerSheet = nil },
                            onStart: { voice, speed in
                                readerSheet = nil
                                generateAudio(voice: voice, speed: speed)
                            })
                    }
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showingNotes) { notesSheet }
            .sheet(item: $noteSheet) { content in
                NoteReferenceSheet(content: content)
                    .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showingAlignmentSheet) {
                NavigationStack { BookCreationView(aligning: current) }
            }
            .sheet(isPresented: $isSharing) { ShareSheet(activityItems: exportItems) }
            .sheet(isPresented: $showingPlayerSettings) {
                PlayerSettingsView(playbackRate: $playbackRate, skipSeconds: $skipSeconds)
                    .presentationDetents([.medium])
            }
            #if os(iOS)
                .safeAreaBar(edge: .bottom, spacing: 0) { bottomBar }
                .scrollEdgeEffectStyle(.hard, for: .bottom)
            #endif
            .onAppear {
                session.rate = Float(playbackRate)
                startPlayback()
            }
            .onChange(of: playbackRate) { _, newValue in session.rate = Float(newValue) }
            // The current chapter follows what the user chose, read or listened to.
            .onChange(of: current.id) {
                playback?.show(current)
            }
            // The session moved, by itself at the end of a chapter or by the user: the highlight goes with it, and a
            // reader that follows playback goes with it into the chapter (decision 6).
            .onChange(of: session.entryID) { sessionMoved() }
            .onChange(of: current.tokens) { playback?.reloadTimings() }
            .onChange(of: current.timingsAreCurrent) { playback?.reloadTimings() }
            // The session's chapter may be realigned or regenerated while another one is current.
            .onChange(of: playback?.other?.timingsStamp) { playback?.reloadTimings() }
            .navigationDestination(item: $sessionEntry) { ReaderView(entry: $0) }
    }

    // MARK: - Content

    @ViewBuilder private var content: some View {
        if let book {
            transcript(book)
        } else if let loadFailure {
            ContentUnavailableView(
                "This book cannot be opened", systemImage: "exclamationmark.triangle", description: Text(loadFailure))
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func transcript(_ book: BookText) -> some View {
        let map = book.map
        // The time of playback changes many times a second: only this scope reads it, not the whole screen.
        return PlaybackTimeScope {
            TranscriptTextView(
                projection: book.projection,
                activeRange: playback?.spokenRange(in: map),
                noteNavigationID: navigationID,
                fontSize: fontSize,
                lineSpacing: lineSpacing,
                fontDesign: activeFont, fontWeight: readerWeight,
                textOpacity: textOpacity,
                highlightColor: highlightColor,
                highlightedTextOpacity: highlightedTextOpacity,
                invertHighlightedText: invertHighlightedText,
                noteNavigationRange: navigationRange,
                noteRanges: noteRanges(in: map),
                // The word is highlighted whenever the session holds a chapter of the book; it moves the view only while
                // the reader follows playback.
                following: playback?.isFollowing ?? false,
                displayMap: book.displayMap,
                onWordTapped: { wordTapped($0, in: map) },
                onCharacterTapped: { noteReferenceTapped(at: $0, in: map) },
                imagePlacements: book.imagePlacements,
                blockStyles: book.blockStyles,
                restoreOffset: openingOffset,
                onVisibleOffset: { scrolled(to: $0, in: map) },
                onScrollStopped: {
                    playback?.apply(.scrollStopped(wordOnScreen: $0, playing: session.playWhenReady))
                },
                allowsNote: { map.chapterRange(of: $0) != nil },
                onAddNote: { addNote(range: $0, quote: $1, in: map) },
                onPlaybackKey: { key in
                    switch key {
                    case .togglePlayback: togglePlayback(in: map)
                    case .skipBackward: playback?.player?.skip(by: -Double(skipSeconds))
                    case .skipForward: playback?.player?.skip(by: Double(skipSeconds))
                    }
                },
                handlesPlaybackKeys: hasAudio
            )
            #if os(macOS)
                .withReaderBar { bottomBar.environment(session) }
            #endif
        }
    }

    // MARK: - Chrome of the current chapter

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button(action: { showingNotes = true }) {
                Label("Notes", systemImage: "note.text")
            }

            Menu {
                Button(action: { readerSheet = .settings }) {
                    Label("Reader Settings", systemImage: "textformat.size")
                }

                if hasAudio {
                    Button(action: { showingPlayerSettings = true }) {
                        Label("Player Settings", systemImage: "slider.horizontal.3")
                    }

                    Divider()

                    Button {
                        readerSheet = .generation
                    } label: {
                        Label("Regenerate Audio", systemImage: "arrow.clockwise")
                    }
                    .disabled(ttsService.isGenerating)

                    Button {
                        showingAlignmentSheet = true
                    } label: {
                        Label("Realign with Audio File…", systemImage: "waveform")
                    }
                    .disabled(ttsService.generatingEntryID == current.id)

                    Button {
                        exportData()
                    } label: {
                        Label("Share…", systemImage: "square.and.arrow.up")
                    }
                    .disabled(isExporting)
                }
            } label: {
                Label("More", systemImage: "ellipsis")
            }
        }
    }

    private var notesSheet: some View {
        NavigationStack {
            NotesView(
                entry: current,
                canSelect: { note in
                    guard let map = book?.map, let identity = map.identity(of: current.id),
                        let range = note.range(in: identity)
                    else { return false }
                    return map.bookRange(chapter: current.id, range: range) != nil
                },
                onSelect: { note in
                    guard let book, let identity = book.map.identity(of: current.id),
                        let range = note.range(in: identity)
                    else { return }
                    open(current, range: range, cause: .note, in: book.map)
                }
            )
            #if os(macOS)
                .frame(width: 480, height: 320)
            #endif
        }
        .presentationDetents([.medium, .large])
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            if let toast {
                Text(toast.text)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(in: Capsule())
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .task(id: toast) {
                        try? await Task.sleep(for: .seconds(1.5))
                        withAnimation { self.toast = nil }
                    }
            }
            if ttsService.isGenerating || SpeechWork.shared.isWaiting(current.id) {
                SpeechProgress(entryID: current.id)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .padding(.horizontal, 16)
            }
            MiniPlayer(shownEntryID: current.id) { miniPlayerTapped($0) }
                #if os(iOS)
                    .environment(\.colorScheme, readerScheme)
                #endif
            if returnControl == .backButton { backToPlaybackButton }
            if session.state == .waiting, session.entryID == current.id {
                Label("Waiting for this chapter's audio", systemImage: "hourglass")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(in: Capsule())
            }
            if hasAudio, let player = playback?.player {
                // As in the reader of one entry. Its Previous and Next move the session, not the reading.
                PlayerBar(
                    viewModel: player, scheme: readerScheme,
                    canMove: { session.entryID == current.id && session.hasNeighbour($0) },
                    move: { playerMoved($0) },
                    toggle: { togglePlayback(in: book?.map) })
            } else {
                HStack(spacing: 12) {
                    moveButton(-1, systemImage: "chevron.left", label: "Previous chapter")
                    addAudioButton
                    moveButton(1, systemImage: "chevron.right", label: "Next chapter")
                }
                #if os(iOS)
                    .environment(\.colorScheme, readerScheme)
                #endif
            }
        }
        .padding(.bottom, hasAudio ? 0 : 8)
        .animation(.spring(duration: 0.3), value: toast)
    }

    /// What takes the reader back to playback, by decision 8.
    private var returnControl: PlaybackReturn {
        PlaybackReturn.control(
            currentIsSessionChapter: session.entryID == current.id, sessionIsPlayed: session.hasMiniPlayer,
            following: playback?.isFollowing ?? false)
    }

    private var backToPlaybackButton: some View {
        Button {
            backToPlayback()
        } label: {
            Label("Back to playback", systemImage: "speaker.wave.2")
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(in: Capsule())
        #if os(iOS)
            .environment(\.colorScheme, readerScheme)
        #endif
    }

    private func moveButton(_ delta: Int, systemImage: String, label: String) -> some View {
        let target = neighbour(delta)
        return Button {
            if let target, let book { open(target, range: nil, cause: .neighbouringChapter, in: book.map) }
        } label: {
            Image(systemName: systemImage)
                .font(.title3)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(in: Circle())
        .disabled(target == nil || book == nil)
        .accessibilityLabel(label)
    }

    private var addAudioButton: some View {
        Menu {
            Button {
                readerSheet = .generation
            } label: {
                Label("Generate Audio…", systemImage: "waveform.badge.plus")
            }
            .disabled(ttsService.isGenerating)

            Button {
                showingAlignmentSheet = true
            } label: {
                Label("Align with Audio File…", systemImage: "waveform")
            }
            .disabled(ttsService.generatingEntryID == current.id)
        } label: {
            Image(systemName: "waveform.badge.plus")
                .font(.title2)
                .frame(width: 52, height: 52)
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .glassEffect(in: Circle())
        .fixedSize()
        .disabled((current.renderedTextLength ?? 0) == 0)
        .accessibilityLabel("Add Audio")
        .help("Add Audio")
    }

    // MARK: - Loading and opening

    private func loadBook() async {
        BooksPerf.memory("chapter open starts")
        // Loading the book text and placing the reader, from the start of this task; not the tap.
        let interval = BooksPerf.begin("chapter.load")
        do {
            let text = try await BookTextBuilder.bookText(for: folder)
            if openingOffset == nil {
                let saved = savedPlaceInCurrentChapter
                openingOffset = BookOpening.offset(
                    chapter: current.id, startRange: startRange,
                    listening: entryPoint == .session ? listeningAtOpen : nil, savedPlace: saved,
                    in: text.map)
                shownPlace = BookPlace(
                    chapter: current.id,
                    offset: startRange?.location ?? (entryPoint == .session ? listeningAtOpen?.location : nil) ?? saved
                        ?? 0)
                // A contents item or a note names a place: it is a navigation and saves the place (decision 7).
                switch entryPoint {
                case .place(let range):
                    if let target = text.map.bookRange(chapter: current.id, range: range) {
                        navigationRange = target
                        navigationID += 1
                        savePlace(of: current, offset: range.location, cause: .opening(range: range))
                    }
                case .chapterStart:
                    savePlace(of: current, offset: 0, cause: .opening(range: nil))
                case .resume, .session:
                    break
                }
            }
            book = text
            loadFailure = nil
            interval.end(
                "chapter \(current.renderedTextLength ?? 0) characters, audio \(hasAudio), timings \(current.tokensHash == FileHashing.emptyHash ? "none" : "present")"
            )
            BooksPerf.memory("chapter opened")
        } catch is CancellationError {
            interval.end("cancelled")
        } catch {
            interval.end("failed")
            loadFailure = error.localizedDescription
        }
    }

    // MARK: - Moving

    /// The chapter `delta` places from the current one in reading order, auxiliary chapters included, whether or not
    /// it has audio.
    private func neighbour(_ delta: Int) -> Entry? {
        let order = BookTextBuilder.readingOrder(of: folder)
        guard let id = BookOpening.neighbour(of: current.id, by: delta, in: order.map(\.id)) else { return nil }
        return order.first { $0.id == id }
    }

    /// A choice of the user: the chapter becomes current and the view scrolls to the place (`range` in the chapter's
    /// own offsets) or to the chapter's start.
    private func open(_ entry: Entry, range: NSRange?, cause: ReadingPlaceSaving.Cause, in map: BookTextMap) {
        let target =
            range.flatMap { map.bookRange(chapter: entry.id, range: $0) }
            ?? BookOpening.startRange(of: entry.id, in: map)
        setCurrent(entry)
        // The user chose a place: the view stays there until they go back to playback (decision 8).
        playback?.choosePlace()
        if let target {
            navigationRange = target
            navigationID += 1
        }
        shownPlace = BookPlace(chapter: entry.id, offset: range?.location ?? 0)
        savePlace(of: entry, offset: range?.location ?? 0, cause: cause)
    }

    private func setCurrent(_ entry: Entry) {
        current = entry
        playback?.show(entry)
    }

    private func chapter(_ id: UUID) -> Entry? {
        BookTextBuilder.readingOrder(of: folder).first { $0.id == id }
    }

    /// A manual scroll stopped with the reading line at `offset` of the book.
    private func scrolled(to offset: Int, in map: BookTextMap) {
        let id = CurrentChapter.after(.scrolled(toOffset: offset), current: current.id, in: map)
        if id != current.id, let entry = chapter(id) { setCurrent(entry) }
        // The place belongs to the chapter at the reading line, which is the current one unless that chapter has no text.
        if let place = map.chapterPlace(atReadingLine: offset),
            let entry = BookTextBuilder.readingOrder(of: folder).first(where: { $0.id == place.entryID })
        {
            shownPlace = BookPlace(chapter: place.entryID, offset: place.offset)
            savePlace(of: entry, offset: place.offset, cause: .manualScroll)
        }
    }

    /// Saves the book's reading place when decision 7 says so: never while playback intends to play a chapter of this
    /// book, and never a chapter's own position. A manual scroll waits until the user has been still for a moment.
    private func savePlace(of entry: Entry, offset: Int, cause: ReadingPlaceSaving.Cause) {
        guard entry.isPrimary,
            ReadingPlaceSaving.saves(cause, playbackHoldsBook: session.intendsToPlay(in: folder))
        else { return }
        readingSave?.cancel()
        guard cause == .manualScroll else {
            folder.setReadingPlace(chapter: entry, offset: offset)
            return
        }
        readingSave = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            // Playback may have started during the pause.
            guard !Task.isCancelled, !session.intendsToPlay(in: folder) else { return }
            folder.setReadingPlace(chapter: entry, offset: offset)
        }
    }

    /// The offset in the current chapter of the book's reading place, when it applies there.
    private var savedPlaceInCurrentChapter: Int? {
        guard entryPoint == .resume, case .place(let chapter, let offset) = folder.placeResolution,
            chapter == current.id
        else { return nil }
        return offset
    }

    // MARK: - Playback

    /// Creates the models of playback once, when the reader appears: it follows playback if it opens at the chapter
    /// the session holds (decision 8). The session is prepared here, on opening, and on Play: not when the user
    /// scrolls past chapters.
    private func startPlayback() {
        guard playback == nil else { return }
        let following = opensFollowing()
        let model = BookPlayback(session: session, following: following) { chapter($0) }
        model.show(current)
        // Before the session loads the chapter, which moves its position.
        listeningAtOpen = model.listeningPlace
        if hasAudio { model.prepareCurrent(restorePosition: true) }
        playback = model
    }

    /// Whether the reader opens following playback (decision 8). Resume compares the reading place with the audio
    /// position in text; the mini-player always follows the session it shows.
    private func opensFollowing() -> Bool {
        switch entryPoint {
        case .session:
            return session.hasMiniPlayer && session.entryID == current.id
        case .chapterStart, .place:
            return false
        case .resume:
            let chapters = BookTextBuilder.readingOrder(of: folder).map(\.id)
            guard session.hasMiniPlayer, let held = session.entryID, chapters.contains(held) else { return false }
            // The reading place is as recent as the audio position while the session plays.
            if session.intendsToPlay(in: folder) { session.savePosition() }
            return PlaybackFollowing.opens(
                opensAt: BookPlace(chapter: current.id, offset: savedPlaceInCurrentChapter ?? 0),
                audioPlace: session.audioTextPlace, sessionIsPlayed: true, atNamedPlace: false)
        }
    }

    /// The session moved to another chapter, or stopped holding one.
    private func sessionMoved() {
        guard let playback else { return }
        playback.refreshSpoken()
        let id = CurrentChapter.afterSessionMoved(
            to: session.entryID, following: playback.isFollowing, current: current.id,
            chapters: BookTextBuilder.readingOrder(of: folder).map(\.id))
        guard id != current.id, let entry = chapter(id) else { return }
        setCurrent(entry)
        // A chapter without timings has no word to follow: the view goes to where it starts.
        guard let book, playback.spokenRange(in: book.map) == nil,
            let start = BookOpening.startRange(of: entry.id, in: book.map)
        else { return }
        navigationRange = start
        navigationID += 1
    }

    /// Play or Pause of the current chapter. Starting to play makes the reader follow, and a reader that was free
    /// goes back to the word.
    private func togglePlayback(in map: BookTextMap?) {
        guard let playback else { return }
        let wasFollowing = playback.isFollowing
        // A free reader plays from the place it shows, in its chapter; a following one continues the session.
        let shown = shownPlace.flatMap { $0.chapter == current.id ? $0.offset : nil }
        playback.togglePlayback(startingAt: shown)
        if playback.isFollowing, !wasFollowing, let map, let target = playback.returnTarget(in: map),
            session.entryID == current.id
        {
            navigationRange = target
            navigationID += 1
        }
    }

    /// "Back to playback" and the mini-player of a chapter of this book: scrolls to the session's word, or to its
    /// paused place, and follows. The player is never touched.
    private func backToPlayback() {
        playback?.apply(.wentBack)
        scrollToSession()
    }

    /// Previous or Next in the player: the session moves, and the reader follows it to the word of the new chapter.
    private func playerMoved(_ direction: PlaybackDirection) {
        playback?.move(direction)
        scrollToSession()
    }

    /// Makes the session's chapter current and scrolls to its word, or its place. The player is never touched.
    private func scrollToSession() {
        guard let playback, let book, let id = session.entryID, let entry = chapter(id) else { return }
        setCurrent(entry)
        if let target = playback.returnTarget(in: book.map) {
            navigationRange = target
            navigationID += 1
        }
    }

    /// The mini-player shows the chapter the session holds. In this book it scrolls this reader; elsewhere it opens
    /// that chapter's reader, as on every other screen.
    private func miniPlayerTapped(_ entry: Entry) {
        let order = BookTextBuilder.readingOrder(of: folder).map(\.id)
        switch PlaybackReturn.tap(sessionChapter: entry.id, inChaptersOfThisBook: order) {
        case .scrollThisReader: backToPlayback()
        case .openReader: sessionEntry = entry
        }
    }

    /// A tap on a word: playback starts there, in the word's own chapter, and the reader follows. A chapter without
    /// current timings does nothing.
    private func wordTapped(_ range: NSRange, in map: BookTextMap) {
        guard let place = map.chapterRange(of: range), let entry = chapter(place.entryID) else { return }
        if playback?.tapWord(in: entry, range: place.range) == true { setCurrent(entry) }
    }

    // MARK: - Notes

    /// The notes of every chapter of the book, at the book's offsets.
    private func noteRanges(in map: BookTextMap) -> [NSRange] {
        notes.compactMap { map.bookRange(of: $0) }
    }

    private func addNote(range: NSRange, quote: String, in map: BookTextMap) {
        // A note stays inside one chapter (decision 9).
        guard let place = map.chapterRange(of: range), let identity = map.identity(of: place.entryID) else { return }
        let note = Note(entryId: place.entryID, quote: quote, range: place.range)
        note.projectionVersion = identity.version
        note.renderedTextHash = identity.hash
        note.markAsUpdated()
        modelContext.insert(note)
        #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
        toast = ToastMessage("Added to Notes")
    }

    /// A tap on a note reference opens its text, in the chapter that holds it. Returns whether it was one.
    private func noteReferenceTapped(at offset: Int, in map: BookTextMap) -> Bool {
        guard let place = map.chapterPlace(atCharacter: offset),
            let entry = BookTextBuilder.readingOrder(of: folder).first(where: { $0.id == place.entryID }),
            let tapped = TappedNoteReference(at: place.offset, in: entry), let document = try? entry.chapterDocument()
        else { return false }
        let text =
            NoteReferenceText.resolve(tapped.reference, in: document, context: modelContext)
            ?? "This note could not be found."
        noteSheet = NoteSheetContent(label: tapped.reference.label, text: text)
        return true
    }

    // MARK: - Actions

    private func generateAudio(voice: String, speed: Double) {
        errorMessage = nil
        let entry = current
        LibraryActivity.shared.run {
            do {
                try await ttsService.generateAudio(for: entry, voiceName: voice, speed: speed)
            } catch {
                print("❌ UI: Generation failed: \(error)")
                errorMessage = "Failed to generate audio: \(error.localizedDescription)"
            }
        }
    }

    private func exportData() {
        isExporting = true
        errorMessage = nil
        ChapterExport.export(current) { result in
            isExporting = false
            switch result {
            case .success(let url):
                exportItems = [url]
                isSharing = true
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
    }
}
