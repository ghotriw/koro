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

enum ReaderBackground {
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
    @State private var changedBookChapter = false
    @State private var shown: Entry
    private let firstEntryID: UUID
    private let startRange: NSRange?
    private let bookEntry: BookEntryPoint?
    /// A move from the player bar is loading: the screen goes where the session goes, including past an entry
    /// that does not load, until the load settles.
    @State private var followsSession = false

    /// - Parameter bookEntry: for a chapter of a book, how the reader is entered when no place is named. Without it
    ///   (the mini-player) the reader opens at the session's place.
    init(entry: Entry, startRange: NSRange? = nil, bookEntry: BookEntryPoint? = nil) {
        _shown = State(initialValue: entry)
        firstEntryID = entry.id
        self.startRange = startRange
        self.bookEntry = bookEntry
    }

    private struct SessionPlace: Equatable {
        var entryID: UUID?
        var isPreparing: Bool
    }

    var body: some View {
        screen
            .keepsInLibrary([shown.id, shown.folder?.id].compactMap { $0 })
    }

    @ViewBuilder private var screen: some View {
        if shown.readerKind == .book, let folder = shown.folder {
            // The whole book in one text view: the current chapter changes without rebuilding the screen.
            BookReaderView(
                folder: folder, entry: shown, entryPoint: startRange.map(BookEntryPoint.place) ?? bookEntry ?? .session)
        } else if shown.readerKind == .sheet {
            // Reached by a way other than the book screen's sheet: the same read-only text, no reading state.
            AuxiliaryChapterScreen(entry: shown)
        } else {
            ReaderScreen(
                entry: shown, startRange: !changedBookChapter && shown.id == firstEntryID ? startRange : nil,
                startsAtBeginning: shown.folder?.kind == .book
                    && (bookEntry == .chapterStart || changedBookChapter),
                onPlayerMove: { followsSession = session.state == .preparing }
            )
            // A new screen state for the new entry; the session is not touched by the old one going away.
            .id(shown.id)
            .onChange(of: SessionPlace(entryID: session.entryID, isPreparing: session.state == .preparing)) {
                guard followsSession else { return }
                if let target = session.currentEntry, target.id != shown.id {
                    changedBookChapter = target.folder?.kind == .book
                    shown = target
                }
                if session.state != .preparing { followsSession = false }
            }
        }
    }
}

private struct ReaderScreen: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(PlaybackSession.self) private var session
    @Bindable var entry: Entry
    /// The user moved the session with Previous or Next in this reader's player bar.
    let onPlayerMove: () -> Void
    @State private var viewModel: PlaybackViewModel
    @ObservedObject private var ttsService = TTSService.shared

    /// Where to position playback on open (e.g. a note tapped in the global Notes screen).
    private let startRange: NSRange?

    @Query private var notes: [Note]
    @State private var showingNotes = false
    /// `startRange` applies to the first appearance only; later ones keep the listener's position.
    @State private var didApplyStartRange = false
    @State private var noteNavigationID = 0
    @State private var noteNavigationRange: NSRange?
    @State private var toast: ToastMessage?
    /// The entry the mini-player opened.
    @State private var sessionEntry: Entry?

    @State private var visibleOffset: Int?
    /// The text `visibleOffset` was made in; nil for the start, which is the same in any.
    @State private var visibleIdentity: TextIdentity?

    init(
        entry: Entry, startRange: NSRange?, startsAtBeginning: Bool, onPlayerMove: @escaping () -> Void
    ) {
        self.entry = entry
        self.startRange = startRange
        _visibleOffset = State(initialValue: startsAtBeginning ? 0 : nil)
        self.onPlayerMove = onPlayerMove
        _viewModel = State(initialValue: PlaybackViewModel(entry: entry, startsAtBeginning: startsAtBeginning))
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
        case settings, generation, audioSettings

        var id: Self { self }
    }

    @State private var readerSheet: ReaderSheet?
    /// Set while the user is asked whether generating may delete the entry's recording.
    @State private var recorded: Entry?
    /// The text of the note reference the reader tapped, shown read-only.
    @State private var noteSheet: NoteSheetContent?

    // Player settings
    @AppStorage("playerPlaybackRate") private var playbackRate: Double = 1.0
    @AppStorage("playerSkipSeconds") private var skipSeconds: Int = 10
    @State private var showingPlayerSettings = false

    // Generation
    @State private var showingAlignmentSheet = false
    @State private var errorMessage: String?

    // Edit / share
    @State private var showingEditSheet = false
    @State private var isSharing = false
    @State private var exportItems: [URL] = []
    @State private var isExporting = false

    private var hasPlaybackSource: Bool { hasAudio || (session.entryID == entry.id && session.liveSpeech != nil) }
    private var showsPlayer: Bool { folderIsBook || hasPlaybackSource || viewModel.speaksText }
    private var hasAudio: Bool { entry.audioFileURL != nil }

    var body: some View {
        transcript
            .background(readerBackground)
            .environment(\.colorScheme, readerScheme)
            #if os(iOS)
                .readerSafeArea()
            #else
                .ignoresSafeArea()
            #endif
            .navigationTitle(entry.title)
            .inlineTitle()
            .confirmsChapterMove(in: session, shown: entry.id, onMoved: onPlayerMove)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button(action: { showingNotes = true }) {
                        Label("Notes", systemImage: "note.text")
                    }

                    Menu {
                        Button(action: { readerSheet = .settings }) {
                            Label("Reader Settings", systemImage: "textformat.size")
                        }

                        if hasPlaybackSource {
                            Button(action: { showingPlayerSettings = true }) {
                                Label("Player Settings", systemImage: "slider.horizontal.3")
                            }
                        }

                        Button(action: { readerSheet = .audioSettings }) {
                            Label("Audio Settings", systemImage: "waveform")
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
                            Button(action: chooseGeneration) {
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
                        } else if showsPlayer {
                            addAudioActions.disabled(hasNoText)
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
            .deletesRecording(of: $recorded) { _ in readerSheet = .generation }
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
                    case .audioSettings:
                        AudioSettingsSheet(folder: entry.folder)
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
                viewModel.attach(to: session, restorePosition: !openAtNote && !viewModel.startsAtBeginning)
                if viewModel.isPlaying {
                    visibleOffset = nil
                }
                if openAtNote, let startRange {
                    navigateToNote(startRange)
                }
                didApplyStartRange = true
            }
            .onDisappear { session.settleReading() }
            .onChange(of: playbackRate) { _, newValue in
                session.rate = Float(newValue)
            }
            .onChange(of: viewModel.isPlaying) { _, playing in
                if playing {
                    viewModel.clearPendingStart()
                    visibleOffset = nil
                }
            }
            .onChange(of: viewModel.soughtWhilePaused) { _, sought in
                if sought { showSoughtWord() }
            }
            // The session's own seeks too, such as from the Lock Screen.
            .onChange(of: session.pausedMove) {
                guard !session.playWhenReady, session.entryID == entry.id else { return }
                viewModel.clearPendingStart()
                showSoughtWord()
            }
            .onChange(of: entry.textIdentity) { textChanged() }
            // The session follows the audio itself; only the timings are the reader's own.
            .onChange(of: entry.tokens) {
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
            if ttsService.isGenerating || SpeechWork.shared.isWaiting(entry.id) {
                SpeechProgress(entryID: entry.id)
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
                WaitingStatusView()
            }
            if showsPlayer {
                playerBar
            } else {
                addAudioButton
                    #if os(iOS)
                        .environment(\.colorScheme, readerScheme)
                    #endif
            }
        }
        .padding(.bottom, showsPlayer ? 0 : 8)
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
                // Paused and read on, the text leads.
                following: viewModel.isPlaying || visibleOffset == nil,
                onWordTapped: viewModel.seekToWord,
                onCharacterTapped: noteReferenceTapped,
                imagePlacements: entry.imagePlacements,
                blockStyles: entry.readerBlockStyles,
                restoreOffset: openingOffset,
                onScrollStarted: { session.cancelReading() },
                onVisibleOffset: readingMoved,
                onAddNote: addNote,
                onPlaybackKey: { key in
                    switch key {
                    case .togglePlayback: togglePlayback()
                    case .skipBackward: viewModel.skip(by: -Double(skipSeconds))
                    case .skipForward: viewModel.skip(by: Double(skipSeconds))
                    }
                },
                handlesPlaybackKeys: hasPlaybackSource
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

    /// Where the text opens, before any word is spoken: the place read to, else nil with audio, whose word shows it.
    private var openingOffset: Int? {
        guard startRange == nil else { return nil }
        if let shownOffset { return shownOffset }
        return hasAudio ? nil : entry.readingPlace
    }

    /// The same rule as in a book: while the entry plays the audio leads the text, otherwise the text leads the audio
    /// and Play starts at the place read to.
    private func readingMoved(_ offset: Int) {
        guard !viewModel.isPlaying else { return }
        viewModel.clearPendingStart()
        show(offset)
        session.readOn(to: BookPlace(chapter: entry.id, offset: offset))
    }

    /// The text leads from `offset`.
    private func show(_ offset: Int) {
        visibleOffset = offset
        visibleIdentity = entry.textIdentity
    }

    /// `visibleOffset` in the text as it is now, also on the render that brings an edit.
    private var shownOffset: Int? {
        guard let visibleOffset, let visibleIdentity else { return visibleOffset }
        return entry.currentOffset(of: visibleOffset, madeIn: visibleIdentity)
    }

    /// An edit moves the place read to with its text, and cleared the saved one.
    private func textChanged() {
        guard visibleIdentity != nil, visibleOffset != nil else { return }
        guard let offset = shownOffset else {
            visibleOffset = nil
            return
        }
        show(offset)
        session.readOn(to: BookPlace(chapter: entry.id, offset: offset))
        session.settleReading()
    }

    /// The user moved the paused audio after reading on: the text goes to its word.
    private func showSoughtWord() {
        visibleOffset = nil
        // Speech that is not made yet may have no word there, but it has its place.
        let place = session.pausedMove.place.flatMap { $0.chapter == entry.id && viewModel.isActive ? $0.offset : nil }
        let length = entry.projection.text.utf16.count
        guard
            let target = viewModel.activeRange
                ?? place.flatMap({ length > 0 ? NSRange(location: min($0, length - 1), length: 1) : nil })
        else { return }
        noteNavigationRange = target
        noteNavigationID += 1
    }

    private func navigateToNote(_ range: NSRange) {
        if viewModel.isPlaying {
            viewModel.show(range)
            visibleOffset = nil
        } else {
            viewModel.clearPendingStart()
            show(range.location)
            session.choosePlace(BookPlace(chapter: entry.id, offset: range.location))
        }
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
        session.canMove(direction, from: entry.id)
    }

    private func move(_ direction: PlaybackDirection) {
        if session.requestMove(direction) { onPlayerMove() }
    }

    private var folderIsBook: Bool { entry.folder?.kind == .book }

    private func togglePlayback() {
        // A scroll updates the visible position before the delayed reading-place save.
        viewModel.togglePlayback(startingAt: shownOffset)
    }

    private var playerBar: some View {
        PlayerBar(
            viewModel: viewModel, scheme: readerScheme, hasSource: hasPlaybackSource,
            canPlay: hasPlaybackSource || !hasNoText, canMove: movesSession, move: move,
            toggle: togglePlayback)
    }

    /// Stands in for the player bar when the entry has nothing to play here. Stays while another entry is being
    /// generated: alignment doesn't depend on speech generation.
    /// A chapter keeps its text in a document, so its `body` is empty; its projected length says whether it has text.
    private var hasNoText: Bool {
        entry.contentKind == .document ? (entry.renderedTextLength ?? 0) == 0 : entry.body.isEmpty
    }

    @ViewBuilder private var addAudioActions: some View {
        Button(action: chooseGeneration) {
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
    }

    private var addAudioButton: some View {
        Menu {
            addAudioActions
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
        GenerationSheet(
            onCancel: { readerSheet = nil },
            onStart: { voice, speed in
                readerSheet = nil
                generateAudio(voice: voice, speed: speed)
            })
    }

    // MARK: - Actions

    /// Asks first when it would delete a recording: also one whose file is only on another device.
    private func chooseGeneration() {
        if entry.hasRecording { recorded = entry } else { readerSheet = .generation }
    }

    private func generateAudio(voice: String, speed: Double) {
        errorMessage = nil
        LibraryActivity.shared.run {
            do {
                try await ttsService.generateAudio(
                    for: entry,
                    voiceName: voice,
                    speed: speed)
            } catch {
                print("❌ UI: Generation failed: \(error)")
                errorMessage = "Failed to generate audio: \(error.localizedDescription)"
            }
        }
    }

    private func exportData() {
        isExporting = true
        errorMessage = nil
        ChapterExport.export(entry) { result in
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
struct PlaybackTimeScope<Content: View>: View {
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
struct NoteReferenceSheet: View {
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
