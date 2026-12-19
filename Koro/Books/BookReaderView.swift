import BookImport
import SwiftData
import SwiftUI

/// The continuous reader of a book (docs/books-continuous-reading.md, step 3): one text view on the text of the whole
/// book, with the chrome of the current chapter around it. Storage, notes, positions and audio stay per chapter.
/// Reading only: playing a chapter in this reader comes with step 4.
struct BookReaderView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(PlaybackSession.self) private var session
    @ObservedObject private var ttsService = TTSService.shared

    private let folder: Folder
    /// A place of the first chapter to open at (a note, a contents anchor), in that chapter's own offsets.
    private let startRange: NSRange?

    /// The current chapter (decision 6). Everything outside the text follows it; the text is never rebuilt for it.
    @State private var current: Entry
    @State private var book: BookText?
    @State private var loadFailure: String?
    /// Where the book opens, in book offsets. Worked out once, when the text has been built.
    @State private var openingOffset: Int?
    @State private var navigationRange: NSRange?
    @State private var navigationID = 0
    @State private var readingSave: Task<Void, Never>?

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

    init(folder: Folder, entry: Entry, startRange: NSRange? = nil) {
        self.folder = folder
        self.startRange = startRange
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
            .onAppear { session.noteReading(current) }
            // The chapter to resume is the current one, however it became current.
            .onChange(of: current.id) { session.noteReading(current) }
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
        let view = TranscriptTextView(
            projection: book.projection,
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
            // Nothing is spoken in this reader yet, and a spoken word will not move the view by itself.
            following: false,
            displayMap: book.displayMap,
            onWordTapped: { _ in },
            onCharacterTapped: { noteReferenceTapped(at: $0, in: map) },
            imagePlacements: book.imagePlacements,
            blockStyles: book.blockStyles,
            restoreOffset: openingOffset,
            onVisibleOffset: { scrolled(to: $0, in: map) },
            allowsNote: { map.chapterRange(of: $0) != nil },
            onAddNote: { addNote(range: $0, quote: $1, in: map) },
            handlesPlaybackKeys: false
        )
        #if os(macOS)
            return view.withReaderBar { bottomBar.environment(session) }
        #else
            return view
        #endif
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
            if ttsService.isGenerating {
                SpeechProgress()
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .padding(.horizontal, 16)
            }
            MiniPlayer(shownEntryID: current.id) { sessionEntry = $0 }
                #if os(iOS)
                    .environment(\.colorScheme, readerScheme)
                #endif
            if session.state == .waiting, session.entryID == current.id {
                Label("Waiting for this chapter's audio", systemImage: "hourglass")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(in: Capsule())
            }
            HStack(spacing: 12) {
                moveButton(-1, systemImage: "chevron.left", label: "Previous chapter")
                // A chapter with audio gets its player bar with playback in this reader (step 4).
                if !hasAudio { addAudioButton }
                moveButton(1, systemImage: "chevron.right", label: "Next chapter")
            }
            #if os(iOS)
                .environment(\.colorScheme, readerScheme)
            #endif
        }
        .padding(.bottom, 8)
        .animation(.spring(duration: 0.3), value: toast)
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
        do {
            let text = try await BookTextBuilder.bookText(for: folder)
            if openingOffset == nil {
                openingOffset = BookOpening.offset(
                    chapter: current.id, startRange: startRange,
                    savedPlace: current.audioFileURL == nil ? current.readingPlace : nil, in: text.map)
                // A note or a contents anchor is a navigation: it saves the place (decision 7).
                if let startRange, let range = text.map.bookRange(chapter: current.id, range: startRange) {
                    navigationRange = range
                    navigationID += 1
                    savePlace(of: current, offset: startRange.location, cause: .opening(range: startRange))
                }
            }
            book = text
            loadFailure = nil
        } catch is CancellationError {
        } catch {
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
        current = entry
        if let target {
            navigationRange = target
            navigationID += 1
        }
        savePlace(of: entry, offset: range?.location ?? 0, cause: cause)
    }

    /// A manual scroll stopped with the reading line at `offset` of the book.
    private func scrolled(to offset: Int, in map: BookTextMap) {
        let id = CurrentChapter.after(.scrolled(toOffset: offset), current: current.id, in: map)
        if id != current.id, let entry = BookTextBuilder.readingOrder(of: folder).first(where: { $0.id == id }) {
            current = entry
        }
        // The place belongs to the chapter at the reading line, which is the current one unless that chapter has no text.
        if let place = map.chapterPlace(atReadingLine: offset),
            let entry = BookTextBuilder.readingOrder(of: folder).first(where: { $0.id == place.entryID })
        {
            savePlace(of: entry, offset: place.offset, cause: .manualScroll)
        }
    }

    /// Saves a chapter's reading place when decision 7 says so. A manual scroll waits until the user has been still
    /// for a moment.
    private func savePlace(of entry: Entry, offset: Int, cause: ReadingPlaceSaving.Cause) {
        guard ReadingPlaceSaving.saves(cause, chapterHasAudio: entry.audioFileURL != nil) else { return }
        readingSave?.cancel()
        guard cause == .manualScroll else {
            entry.recordReadingPlace(offset: offset)
            return
        }
        readingSave = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, entry.audioFileURL == nil else { return }
            entry.recordReadingPlace(offset: offset)
        }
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
        Task {
            do {
                try await ttsService.generateAudio(for: entry, voiceName: voice, speed: Float(speed))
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
