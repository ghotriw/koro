import BookImport
import SwiftData
import SwiftUI

enum ReaderAppearance: String, CaseIterable {
    case system = "System"
    case light = "Light"
    case dark = "Dark"

    func resolve(_ system: ColorScheme) -> ColorScheme {
        switch self {
        case .system: system
        case .light: .light
        case .dark: .dark
        }
    }
}

private enum ReaderBackground {
    // Use the old preset until the user first adjusts the slider.
    static let initialSoftness: Double = {
        switch UserDefaults.standard.string(forKey: "readerTheme") {
        case "Soft": 0.5
        case "Dim": 1
        case "System": 0
        default: 0.3
        }
    }()

    static func color(for scheme: ColorScheme, softness: Double) -> Color {
        // Move white and black toward gray by up to 18% in sRGB.
        let offset = 0.18 * min(max(softness, 0), 1)
        return Color(.sRGB, white: scheme == .dark ? offset : 1 - offset)
    }
}

/// The reader of one entry. It is the whole screen in the navigation stack, and replaces its content with the
/// next or previous entry's when the user presses Previous or Next in its own player bar: the stack does not grow
/// and the session keeps playing. The session itself never moves the screen: after an automatic advance, or Next
/// from the Lock Screen or headphones, the reader stays where it is.
struct ReaderView: View {
    @Environment(PlaybackSession.self) private var session
    @State private var shown: Entry
    private let firstEntryID: UUID
    private let startRange: NSRange?
    /// A move from the player bar is loading: the screen goes where the session goes, including past an entry
    /// that does not load, until the load settles.
    @State private var followsSession = false

    init(entry: Entry, startRange: NSRange? = nil) {
        _shown = State(initialValue: entry)
        firstEntryID = entry.id
        self.startRange = startRange
    }

    private struct SessionPlace: Equatable {
        var entryID: UUID?
        var isPreparing: Bool
    }

    var body: some View {
        ReaderScreen(
            entry: shown, startRange: shown.id == firstEntryID ? startRange : nil,
            onPlayerMove: { followsSession = session.state == .preparing },
            onShow: { shown = $0 }
        )
        // A new screen state for the new entry; the session is not touched by the old one going away.
        .id(shown.id)
        .onChange(of: SessionPlace(entryID: session.entryID, isPreparing: session.state == .preparing)) {
            guard followsSession else { return }
            if let target = session.currentEntry, target.id != shown.id { shown = target }
            if session.state != .preparing { followsSession = false }
        }
    }
}

private struct ReaderScreen: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(PlaybackSession.self) private var session
    @Bindable var entry: Entry
    /// The user moved the session with Previous or Next in this reader's player bar.
    let onPlayerMove: () -> Void
    /// Replaces this screen's chapter with another one of the book, for reading without audio.
    let onShow: (Entry) -> Void
    @StateObject private var viewModel: PlaybackViewModel
    @ObservedObject private var ttsService = TTSService.shared

    /// Where to position playback on open (e.g. a note tapped in the global Notes screen).
    private let startRange: NSRange?

    @Query private var notes: [Note]
    @State private var showingNotes = false
    /// `startRange` applies to the first appearance only; later ones keep the listener's position.
    @State private var didApplyStartRange = false
    @State private var noteNavigationID = 0
    @State private var readingSave: Task<Void, Never>?
    @State private var noteNavigationRange: NSRange?
    @State private var toast: ToastMessage?
    /// The entry the mini-player opened.
    @State private var sessionEntry: Entry?

    init(
        entry: Entry, startRange: NSRange?, onPlayerMove: @escaping () -> Void, onShow: @escaping (Entry) -> Void
    ) {
        self.entry = entry
        self.startRange = startRange
        self.onPlayerMove = onPlayerMove
        self.onShow = onShow
        _viewModel = StateObject(wrappedValue: PlaybackViewModel(entry: entry))
        let entryId = entry.id
        _notes = Query(filter: #Predicate<Note> { $0.entryId == entryId })
    }

    // Reader appearance
    @Environment(\.colorScheme) private var systemScheme
    @AppStorage("readerAppearance") private var appearance: ReaderAppearance = .system
    private var readerScheme: ColorScheme { appearance.resolve(systemScheme) }

    @AppStorage("readerFontSize") private var fontSize: Double = 20
    @AppStorage("readerLineSpacing") private var lineSpacing: Double = 1.2
    @AppStorage("readerFontWeight") private var readerWeight: ReaderFontWeight = .regular
    @State private var activeFont: ReaderFontDesign = .standard
    @State private var unavailableFont: ReaderFontDesign?
    @AppStorage("readerFontDesign") private var fontDesign: ReaderFontDesign = .standard
    @AppStorage("readerBackgroundSoftness") private var backgroundSoftness = ReaderBackground.initialSoftness
    @AppStorage("readerTextOpacity") private var textOpacity: Double = 0.95

    private var readerBackground: Color {
        ReaderBackground.color(for: readerScheme, softness: backgroundSoftness)
    }
    @AppStorage("readerHighlightedTextOpacity") private var highlightedTextOpacity = 1.0
    @AppStorage("readerInvertHighlightedText") private var invertHighlightedText = false
    @AppStorage("readerHighlightColor") private var highlightColor: HighlightColor = .yellow
    private enum ReaderSheet: Identifiable {
        case settings, generation

        var id: Self { self }
    }

    @State private var readerSheet: ReaderSheet?
    /// The text of the note reference the reader tapped, shown read-only.
    @State private var noteSheet: NoteSheetContent?

    // Player settings
    @AppStorage("playerPlaybackRate") private var playbackRate: Double = 1.0
    @AppStorage("playerSkipSeconds") private var skipSeconds: Int = 10
    @AppStorage("playerShowsRemainingTime") private var showsRemainingTime = false
    @State private var showingPlayerSettings = false

    // Generation
    @AppStorage("lastSelectedVoice") private var selectedVoice = "af_heart"
    @AppStorage("lastSelectedSpeed") private var selectedSpeed: Double = 1.0
    @State private var showingAlignmentSheet = false
    @State private var errorMessage: String?

    // Edit / share
    @State private var showingEditSheet = false
    @State private var isSharing = false
    @State private var exportItems: [URL] = []
    @State private var isExporting = false

    private var hasAudio: Bool { entry.audioFileURL != nil }

    var body: some View {
        transcript
            .background(readerBackground)
            .environment(\.colorScheme, readerScheme)
            .ignoresSafeArea()
            .navigationTitle(entry.title)
            .inlineTitle()
            .toolbar {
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
                        }

                        Divider()

                        if !entry.isReadOnly {
                            Button {
                                showingEditSheet = true
                            } label: {
                                Label("Edit Text", systemImage: "pencil")
                            }
                        }

                        if hasAudio {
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
                            // Generation would overwrite the alignment of the entry it is working on.
                            .disabled(ttsService.generatingEntryID == entry.id)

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
            .alert(
                "Error",
                isPresented: Binding(
                    get: { errorMessage != nil },
                    set: { if !$0 { errorMessage = nil } }
                )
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
                        generationSheet
                    }
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showingNotes) {
                NavigationStack {
                    NotesView(
                        entry: entry,
                        canSelect: { note in
                            note.range(in: entry.textIdentity).map { !hasAudio || viewModel.canSeek(to: $0) } ?? false
                        },
                        onSelect: { note in
                            if let range = note.range(in: entry.textIdentity) {
                                navigateToNote(range)
                            }
                        }
                    )
                    #if os(macOS)
                        .frame(width: 480, height: 320)
                    #endif
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(item: $noteSheet) { content in
                NoteReferenceSheet(content: content)
                    .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showingEditSheet) {
                NavigationStack {
                    EntryEditView(entry: entry)
                }
            }
            .sheet(isPresented: $showingAlignmentSheet) {
                NavigationStack {
                    BookCreationView(aligning: entry)
                }
            }
            .sheet(isPresented: $isSharing) {
                ShareSheet(activityItems: exportItems)
            }
            .sheet(isPresented: $showingPlayerSettings) {
                PlayerSettingsView(playbackRate: $playbackRate, skipSeconds: $skipSeconds)
                    .presentationDetents([.medium])
            }
            #if os(iOS)
                .safeAreaBar(edge: .bottom, spacing: 0) { bottomBar }
                .scrollEdgeEffectStyle(.hard, for: .bottom)
            #endif
            .onAppear {
                let openAtNote = startRange != nil && !didApplyStartRange
                session.noteReading(entry)
                session.rate = Float(playbackRate)
                viewModel.attach(to: session, restorePosition: !openAtNote)
                if openAtNote, let startRange {
                    navigateToNote(startRange)
                }
                didApplyStartRange = true
            }
            .onChange(of: playbackRate) { _, newValue in
                session.rate = Float(newValue)
            }
            // The session follows the audio itself; only the timings are the reader's own.
            .onChange(of: entry.tokens) {
                viewModel.loadTokens()
            }
            .onChange(of: entry.timingsAreCurrent) {
                viewModel.loadTokens()
            }
            // Playback and saving the position belong to the session; leaving the reader changes neither.
            .navigationDestination(item: $sessionEntry) { ReaderView(entry: $0) }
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
            MiniPlayer(shownEntryID: entry.id) { sessionEntry = $0 }
                #if os(iOS)
                    .environment(\.colorScheme, readerScheme)
                #endif
            if session.state == .waiting, session.entryID == entry.id {
                // The session stopped on this chapter: there is nothing to play yet, and it will start by itself.
                Label("Waiting for this chapter's audio", systemImage: "hourglass")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(in: Capsule())
            }
            if hasAudio {
                playerBar
            } else {
                HStack(spacing: 12) {
                    if folderIsBook {
                        readingMoveButtons
                    } else {
                        addAudioButton
                    }
                }
                #if os(iOS)
                    .environment(\.colorScheme, readerScheme)
                #endif
            }
        }
        .padding(.bottom, hasAudio ? 0 : 8)
        .animation(.spring(duration: 0.3), value: toast)
    }

    // MARK: - Transcript

    @ViewBuilder private var transcript: some View {
        if let problem = entry.documentProblem {
            // Only this chapter fails; the others open.
            ContentUnavailableView(
                "This chapter cannot be opened", systemImage: "exclamationmark.triangle",
                description: Text(problem))
        } else {
            readableTranscript
        }
    }

    private var readableTranscript: some View {
        PlaybackTimeScope {
            TranscriptTextView(
                projection: entry.projection,
                activeRange: viewModel.activeRange,
                noteNavigationID: noteNavigationID,
                fontSize: fontSize,
                lineSpacing: lineSpacing,
                fontDesign: activeFont, fontWeight: readerWeight,
                textOpacity: textOpacity,
                highlightColor: highlightColor,
                highlightedTextOpacity: highlightedTextOpacity,
                invertHighlightedText: invertHighlightedText,
                noteNavigationRange: noteNavigationRange,
                noteRanges: notes.compactMap { $0.range(in: entry.textIdentity) },
                onWordTapped: viewModel.seekToWord,
                onCharacterTapped: noteReferenceTapped,
                imagePlacements: entry.imagePlacements,
                blockStyles: entry.readerBlockStyles,
                restoreOffset: hasAudio || startRange != nil ? nil : entry.readingPlace,
                onVisibleOffset: readingMoved,
                onAddNote: addNote,
                onPlaybackKey: { key in
                    switch key {
                    case .togglePlayback: viewModel.togglePlayback()
                    case .skipBackward: viewModel.skip(by: -Double(skipSeconds))
                    case .skipForward: viewModel.skip(by: Double(skipSeconds))
                    }
                },
                handlesPlaybackKeys: hasAudio
            )
            #if os(macOS)
                .withReaderBar { bottomBar.environment(session) }
            #endif
        }
    }

    /// A tap on a note reference opens its text, whatever its label holds; any other tap on a word seeks, as before.
    /// Ordinary links do nothing. Returns whether the tap was a note reference.
    private func noteReferenceTapped(at offset: Int) -> Bool {
        guard let tapped = TappedNoteReference(at: offset, in: entry), let document = try? entry.chapterDocument()
        else { return false }
        let text =
            NoteReferenceText.resolve(tapped.reference, in: document, context: modelContext)
            ?? "This note could not be found."
        noteSheet = NoteSheetContent(label: tapped.reference.label, text: text)
        return true
    }

    /// Without audio the reader is the only thing that moves the place: it saves where the user has read to, once
    /// they stop scrolling. With audio the session owns the position, and scrolling the text changes nothing.
    private func readingMoved(_ offset: Int) {
        guard !hasAudio else { return }
        readingSave?.cancel()
        readingSave = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, !hasAudio else { return }
            entry.recordReadingPlace(offset: offset)
        }
    }

    private func navigateToNote(_ range: NSRange) {
        viewModel.show(range)
        // A paused reader can navigate to the same word more than once.
        noteNavigationRange = range
        noteNavigationID += 1
    }

    private func addNote(range: NSRange, quote: String) {
        let note = Note(entryId: entry.id, quote: quote, range: range)
        // The range was chosen in the text on screen.
        let identity = entry.textIdentity
        note.projectionVersion = identity.version
        note.renderedTextHash = identity.hash
        note.markAsUpdated()
        modelContext.insert(note)
        #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
        toast = ToastMessage("Added to Notes")
    }

    /// Previous and next drive the session, so they apply while it holds this reader's entry and the folder has an
    /// entry to play in that direction.
    private func movesSession(_ direction: PlaybackDirection) -> Bool {
        session.entryID == entry.id && session.hasNeighbour(direction)
    }

    private func move(_ direction: PlaybackDirection) {
        if direction == .forward { session.next() } else { session.previous() }
        onPlayerMove()
    }

    /// The book chapters before and after this one in reading order, whether or not they have audio. Worked out
    /// once for both buttons.
    private var readingNeighbours: (previous: Entry?, next: Entry?) {
        guard let folder = entry.folder, folder.kind == .book else { return (nil, nil) }
        let entries = folder.entries.filter { !$0.isDeleted }
        let candidates = entries.map {
            PlaybackCandidate(
                id: $0.id, createdAt: $0.createdAt, sortOrder: $0.sortOrder, hasAudio: false, isPrimary: $0.isPrimary)
        }
        let ids = NextEntry.readingNeighbours(of: entry.id, in: candidates)
        return (entries.first { $0.id == ids.previous }, entries.first { $0.id == ids.next })
    }

    /// Previous and Next for a chapter without audio, which has no player bar: the text is read in book order.
    @ViewBuilder private var readingMoveButtons: some View {
        let neighbours = readingNeighbours
        readingMoveButton(neighbours.previous, systemImage: "chevron.left", label: "Previous chapter")
        addAudioButton
        readingMoveButton(neighbours.next, systemImage: "chevron.right", label: "Next chapter")
    }

    private func readingMoveButton(_ target: Entry?, systemImage: String, label: String) -> some View {
        Button {
            if let target { onShow(target) }
        } label: {
            Image(systemName: systemImage)
                .font(.title3)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(in: Circle())
        .disabled(target == nil)
        .accessibilityLabel(label)
    }

    private var folderIsBook: Bool { entry.folder?.kind == .book }

    private var playerBar: some View {
        VStack(spacing: 0) {
            PlaybackTimeScope {
                let duration = viewModel.duration ?? 0
                let elapsed = viewModel.currentTime
                let progress = duration > 0 ? min(max(elapsed / duration, 0), 1) : 0
                Button {
                    showsRemainingTime.toggle()
                } label: {
                    HStack(spacing: 10) {
                        Text(formatTimer(elapsed))
                        Capsule()
                            .fill(.primary.opacity(0.15))
                            .overlay {
                                Capsule()
                                    .fill(.primary.opacity(0.75))
                                    .scaleEffect(x: progress, y: 1, anchor: .leading)
                            }
                            .frame(height: 3)
                        Text(timerText)
                    }
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(height: 32)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(showsRemainingTime ? "Elapsed and remaining time" : "Elapsed and total time")
                .accessibilityValue(Text("\(formatTimer(elapsed)), \(timerText)"))
            }

            HStack(spacing: 0) {
                Button(action: { move(.backward) }) {
                    transportIcon("backward.end.fill", size: 14)
                }
                .disabled(!movesSession(.backward))
                .accessibilityLabel("Previous")

                Button(action: { viewModel.skip(by: -Double(skipSeconds)) }) {
                    transportIcon("gobackward.\(skipSeconds)", size: 21)
                }
                .accessibilityLabel("Skip back \(skipSeconds) seconds")
                #if os(macOS)
                    .keyboardShortcut(.leftArrow, modifiers: [])
                #endif

                Button(action: viewModel.togglePlayback) {
                    Image(systemName: viewModel.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 29))
                        .frame(width: 64, height: 44)
                        .contentShape(Circle())
                }
                .accessibilityLabel(viewModel.isPlaying ? "Pause" : "Play")
                #if os(macOS)
                    .keyboardShortcut(.space, modifiers: [])
                #endif

                Button(action: { viewModel.skip(by: Double(skipSeconds)) }) {
                    transportIcon("goforward.\(skipSeconds)", size: 21)
                }
                .accessibilityLabel("Skip forward \(skipSeconds) seconds")
                #if os(macOS)
                    .keyboardShortcut(.rightArrow, modifiers: [])
                #endif

                Button(action: { move(.forward) }) {
                    transportIcon("forward.end.fill", size: 14)
                }
                .disabled(!movesSession(.forward))
                .accessibilityLabel("Next")
            }
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 420)
        .padding(.horizontal, 24)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .environment(\.colorScheme, readerScheme)
    }

    private func transportIcon(_ symbol: String, size: CGFloat) -> some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: .medium))
            .frame(minWidth: 44, maxWidth: 56, minHeight: 44)
            .contentShape(Rectangle())
    }

    /// Stands in for the player bar until the entry has audio. Stays while another entry is being
    /// generated: alignment doesn't depend on speech generation.
    /// A chapter keeps its text in a document, so its `body` is empty; its projected length says whether it has text.
    private var hasNoText: Bool {
        entry.contentKind == .document ? (entry.renderedTextLength ?? 0) == 0 : entry.body.isEmpty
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
            // Generation would overwrite the alignment of the entry it is working on.
            .disabled(ttsService.generatingEntryID == entry.id)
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
        .disabled(hasNoText)
        .accessibilityLabel("Add Audio")
        .help("Add Audio")
    }

    // MARK: - Generation sheet

    private var generationSheet: some View {
        NavigationStack {
            Form {
                SpeechSettings(selectedVoice: $selectedVoice, selectedSpeed: $selectedSpeed)
            }
            #if os(macOS)
                .formStyle(.grouped)
                .frame(width: 480, height: 350)
            #endif
            .navigationTitle("Generate Audio")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { readerSheet = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(ttsService.isLoading(voice: selectedVoice) ? "Loading…" : "Start") {
                        readerSheet = nil
                        generateAudio()
                    }
                    .disabled(!ttsService.canGenerate(voice: selectedVoice))
                }
            }
        }
    }

    // MARK: - Actions

    private func generateAudio() {
        errorMessage = nil
        Task {
            do {
                try await ttsService.generateAudio(
                    for: entry,
                    voiceName: selectedVoice,
                    speed: Float(selectedSpeed))
            } catch {
                print("❌ UI: Generation failed: \(error)")
                errorMessage = "Failed to generate audio: \(error.localizedDescription)"
            }
        }
    }

    private func exportData() {
        isExporting = true
        errorMessage = nil

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let safeTitle = entry.title.components(separatedBy: CharacterSet.alphanumerics.inverted).joined(separator: "_")
        let folderURL = tempDir.appendingPathComponent(safeTitle)
        try? fm.createDirectory(at: folderURL, withIntermediateDirectories: true)

        var exportedAudioFileName: String? = nil
        if let savedURL = entry.audioFileURL {
            let documentsURL = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let currentAudioURL = documentsURL.appendingPathComponent(savedURL.lastPathComponent)

            if fm.fileExists(atPath: currentAudioURL.path) {
                let ext = currentAudioURL.pathExtension
                let audioName = "\(safeTitle).\(ext)"
                exportedAudioFileName = audioName
                let destAudio = folderURL.appendingPathComponent(audioName)
                try? fm.copyItem(at: currentAudioURL, to: destAudio)
            } else {
                print("❌ Export: Audio file NOT found at: \(currentAudioURL.path)")
            }
        }

        let textFileName = "\(safeTitle).txt"
        let textURL = folderURL.appendingPathComponent(textFileName)
        try? entry.body.write(to: textURL, atomically: true, encoding: .utf8)

        var tokensFileName: String? = nil
        // Timings made for other text would be taken as the text's own on import.
        if entry.timingsAreCurrent, let tokensData = entry.tokens {
            let name = "\(safeTitle)_tokens.json"
            tokensFileName = name
            let tokensURL = folderURL.appendingPathComponent(name)
            try? tokensData.write(to: tokensURL)
        }

        let manifest: [String: Any] = [
            "version": 1,
            "title": entry.title,
            "audio_filename": exportedAudioFileName ?? "",
            "text_filename": textFileName,
            "tokens_filename": tokensFileName ?? "",
        ]
        if let manifestData = try? JSONSerialization.data(withJSONObject: manifest, options: .prettyPrinted) {
            let manifestURL = folderURL.appendingPathComponent("manifest.json")
            try? manifestData.write(to: manifestURL)
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let coordinator = NSFileCoordinator()
            var coordinatorError: NSError?
            let fm = FileManager.default
            coordinator.coordinate(readingItemAt: folderURL, options: .forUploading, error: &coordinatorError) {
                zipURL in
                let finalZipURL = tempDir.appendingPathComponent("\(safeTitle).zip")
                do {
                    try fm.copyItem(at: zipURL, to: finalZipURL)
                    DispatchQueue.main.async {
                        self.exportItems = [finalZipURL]
                        self.isExporting = false
                        self.isSharing = true
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.isExporting = false
                        self.errorMessage = "Failed to copy archive: \(error.localizedDescription)"
                    }
                }
            }
            if let error = coordinatorError {
                DispatchQueue.main.async {
                    self.isExporting = false
                    self.errorMessage = "Failed to create archive: \(error.localizedDescription)"
                }
            }
        }
    }

    private var timerText: String {
        guard let duration = viewModel.duration else { return "–:––" }
        guard showsRemainingTime else { return formatTimer(duration) }
        let remaining = max(0, duration - viewModel.currentTime)
        return remaining > 0 ? "−" + formatTimer(remaining.rounded(.up)) : "0:00"
    }

    private func formatTimer(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

struct SettingsView: View {
    #if os(macOS)
        @Environment(\.dismiss) private var dismiss
    #endif
    @Binding var fontSize: Double
    @Binding var lineSpacing: Double
    @Binding var fontDesign: ReaderFontDesign
    @Binding var readerWeight: ReaderFontWeight
    let unavailableFont: ReaderFontDesign?
    @Binding var appearance: ReaderAppearance
    @Binding var backgroundSoftness: Double
    @Binding var textOpacity: Double
    @Binding var highlightColor: HighlightColor
    @Binding var highlightedTextOpacity: Double
    @Binding var invertHighlightedText: Bool

    private var fontSizeSlider: some View {
        HStack {
            #if os(iOS)
                Image(systemName: "textformat.size.larger")
                    .accessibilityHidden(true)
            #endif
            Slider(value: $fontSize, in: 14...32, step: 1) {
                Text("Font Size")
            }
            .labelsHidden()
            .accessibilityLabel("Font Size")
            .accessibilityValue(Text("\(Int(fontSize)) points"))
            Text("\(Int(fontSize)) pt")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 36, alignment: .trailing)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
    }

    private func percentageSlider(
        _ title: LocalizedStringKey, value: Binding<Double>, minimum: Double = 0
    ) -> some View {
        let percentage = Text(value.wrappedValue, format: .percent.precision(.fractionLength(0)))
        let slider = Slider(value: value, in: minimum...1, step: 0.05) {
            Text(title)
        }
        .labelsHidden()
        .accessibilityLabel(Text(title))
        .accessibilityValue(percentage)

        let readout =
            percentage
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(minWidth: 36, alignment: .trailing)
            .accessibilityHidden(true)

        #if os(macOS)
            return LabeledContent(title) {
                HStack {
                    slider
                    readout
                }
                .accessibilityElement(children: .contain)
            }
        #else
            return VStack {
                HStack {
                    Text(title)
                    Spacer()
                    readout
                }
                slider
            }
        #endif
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Theme") {
                    Picker("Appearance", selection: $appearance) {
                        ForEach(ReaderAppearance.allCases, id: \.self) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section("Highlighted Word") {
                    Picker("Highlight Color", selection: $highlightColor) {
                        ForEach(HighlightColor.allCases) { color in
                            Text(color.rawValue).tag(color)
                        }
                    }
                    percentageSlider("Word Opacity", value: $highlightedTextOpacity, minimum: 0.3)
                    Toggle("Invert Text Color", isOn: $invertHighlightedText)
                }

                Section("Contrast") {
                    percentageSlider("Background Softness", value: $backgroundSoftness)
                    percentageSlider("Text Opacity", value: $textOpacity, minimum: 0.3)
                }

                Section("Typography") {
                    Picker("Font Style", selection: $fontDesign) {
                        ForEach(ReaderFontDesign.allCases) { design in
                            Text(design.title).tag(design)
                        }
                    }
                    Picker(
                        "Weight",
                        selection: Binding(
                            get: { fontDesign.weights.contains(readerWeight) ? readerWeight : .regular },
                            set: { readerWeight = $0 }
                        )
                    ) {
                        ForEach(fontDesign.weights, id: \.self) { weight in
                            Text(weight.rawValue).tag(weight)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(fontDesign.weights.count == 1)
                    if let unavailableFont {
                        Text("\(unavailableFont.title) is unavailable. Using San Francisco.")
                            .font(.caption)
                    }
                }

                Section("Text Settings") {
                    #if os(macOS)
                        LabeledContent("Font Size") {
                            fontSizeSlider
                        }
                        LabeledContent("Line Spacing") {
                            HStack {
                                Slider(value: $lineSpacing, in: 1.0...2.0, step: 0.1) {
                                    Text("Line Spacing")
                                }
                                .labelsHidden()
                                .accessibilityLabel("Line Spacing")
                                .accessibilityValue(
                                    Text("\(lineSpacing, format: .number.precision(.fractionLength(1)))×"))
                                Text("\(lineSpacing, format: .number.precision(.fractionLength(1)))×")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 36, alignment: .trailing)
                                    .accessibilityHidden(true)
                            }
                            .accessibilityElement(children: .contain)
                        }
                    #else
                        fontSizeSlider

                        HStack {
                            Image(systemName: "line.3.horizontal")
                            Slider(value: $lineSpacing, in: 1.0...2.0, step: 0.1)
                            Text(String(format: "%.1fx", lineSpacing))
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    #endif
                }
            }
            #if os(macOS)
                .formStyle(.columns)
                .fixedSize(horizontal: false, vertical: true)
                .padding(24)
                .frame(width: 440)
            #endif
            .navigationTitle("Reader Settings")
            .inlineTitle()
            #if os(macOS)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
            #endif
        }
    }
}

/// Keeps reads of the playback time, which changes many times a second, out of `ReaderView.body`:
/// re-evaluating that rebuilds the toolbar menu and the open sheets, which then miss taps.
private struct PlaybackTimeScope<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

struct PlayerSettingsView: View {
    @Binding var playbackRate: Double
    @Binding var skipSeconds: Int
    @Environment(\.dismiss) private var dismiss

    private let rates: [Double] = [0.7, 0.8, 0.9, 1.0, 1.25, 1.5, 1.75]
    private let skipOptions: [Int] = [5, 10, 15, 30, 45, 60]

    var body: some View {
        NavigationStack {
            Form {
                #if os(macOS)
                    Picker("Playback Speed", selection: $playbackRate) {
                        rateOptions
                    }
                    .pickerStyle(.menu)
                    Picker("Skip Interval", selection: $skipSeconds) {
                        intervalOptions
                    }
                    .pickerStyle(.menu)
                #else
                    Section("Playback Speed") {
                        Picker("Speed", selection: $playbackRate) {
                            rateOptions
                        }
                        .pickerStyle(.segmented)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    }

                    Section("Skip Interval") {
                        Picker("Seconds", selection: $skipSeconds) {
                            intervalOptions
                        }
                        .pickerStyle(.segmented)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    }
                #endif
            }
            #if os(macOS)
                .formStyle(.columns)
                .fixedSize(horizontal: false, vertical: true)
                .padding(24)
                .frame(width: 340)
            #endif
            .navigationTitle("Player")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private var rateOptions: some View {
        ForEach(rates, id: \.self) { rate in
            Text(String(format: "%g×", rate)).tag(rate)
        }
    }

    private var intervalOptions: some View {
        ForEach(skipOptions, id: \.self) { seconds in
            Text("\(seconds)s").tag(seconds)
        }
    }

}

// MARK: - Notes of a book

struct NoteSheetContent: Identifiable, Equatable {
    let id = UUID()
    let label: String
    let text: String
}

/// A read-only sheet with the text of a note reference, whichever chapter holds the note.
private struct NoteReferenceSheet: View {
    let content: NoteSheetContent
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(content.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle("Note \(content.label)")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: dialogConfirmationPlacement) { Button("Done") { dismiss() } }
            }
            #if os(macOS)
                .frame(width: 480, height: 320)
            #endif
        }
    }
}
