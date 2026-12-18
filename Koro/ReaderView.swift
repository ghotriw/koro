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
            onPlayerMove: { followsSession = session.state == .preparing }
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
    @StateObject private var viewModel: PlaybackViewModel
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

    init(entry: Entry, startRange: NSRange?, onPlayerMove: @escaping () -> Void) {
        self.entry = entry
        self.startRange = startRange
        self.onPlayerMove = onPlayerMove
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
            #if os(macOS)
                // Keep the page color below the native title bar, which follows the window.
                .background(readerBackground, ignoresSafeAreaEdges: [])
                .clipped()
            #else
                .background(readerBackground)
            #endif
            .environment(\.colorScheme, readerScheme)
            #if os(iOS)
                .ignoresSafeArea()
            #endif
            .navigationTitle(entry.title)
            .inlineTitle()
            #if os(macOS)
                .toolbarBackground(Color(nsColor: .windowBackgroundColor), for: .windowToolbar)
                .toolbarBackground(.visible, for: .windowToolbar)
            #endif
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button(action: { showingNotes = true }) {
                        Label("Notes", systemImage: "note.text")
                    }

                    Menu {
                        Button(action: { readerSheet = .settings }) {
                            Label("Reader Settings", systemImage: "textformat.size")
                        }

                        Button {
                            showingEditSheet = true
                        } label: {
                            Label("Edit Text", systemImage: "pencil")
                        }

                        if hasAudio {
                            Button {
                                readerSheet = .generation
                            } label: {
                                Label("Regenerate Audio", systemImage: "arrow.clockwise")
                            }
                            .disabled(ttsService.isGenerating)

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
                            note.range.map { !hasAudio || viewModel.canSeek(to: $0) } ?? false
                        },
                        onSelect: { note in
                            if let range = note.range {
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
            .safeAreaInset(edge: .bottom, spacing: 0) {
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
                    if hasAudio {
                        playerBar
                            #if os(iOS)
                                .environment(\.colorScheme, readerScheme)
                            #endif
                    } else {
                        addAudioButton
                            #if os(iOS)
                                .environment(\.colorScheme, readerScheme)
                            #endif
                    }
                }
                .padding(.bottom, hasAudio ? 0 : 8)
                .animation(.spring(duration: 0.3), value: toast)
            }
            .onAppear {
                let openAtNote = startRange != nil && !didApplyStartRange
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
            // Playback and saving the position belong to the session; leaving the reader changes neither.
            .navigationDestination(item: $sessionEntry) { ReaderView(entry: $0) }
    }

    // MARK: - Transcript

    private var transcript: some View {
        PlaybackTimeScope {
            TranscriptTextView(
                text: entry.body,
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
                noteRanges: notes.compactMap(\.range),
                onWordTapped: viewModel.seekToWord,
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

    private var playerBar: some View {
        ZStack {
            GlassEffectContainer {
                HStack(spacing: 6) {
                    Button(action: { showingPlayerSettings = true }) {
                        Image(systemName: "ellipsis")
                            .font(.title2)
                            .foregroundStyle(.primary)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .glassEffect(in: Circle())
                    .frame(width: 64, alignment: .leading)

                    Spacer(minLength: 0)

                    HStack(spacing: 0) {
                        Button(action: { move(.backward) }) {
                            Image(systemName: "backward.end.fill")
                                .font(.body)
                                .foregroundStyle(.primary)
                        }
                        .disabled(!movesSession(.backward))
                        .accessibilityLabel("Previous")
                        Spacer(minLength: 10)
                        Button(action: { viewModel.skip(by: -Double(skipSeconds)) }) {
                            Image(systemName: "gobackward.\(skipSeconds)")
                                .font(.title2)
                                .foregroundStyle(.primary)
                        }
                        #if os(macOS)
                            .keyboardShortcut(.leftArrow, modifiers: [])
                        #endif
                        Spacer(minLength: 56)
                            .frame(maxWidth: 140)
                        Button(action: { viewModel.skip(by: Double(skipSeconds)) }) {
                            Image(systemName: "goforward.\(skipSeconds)")
                                .font(.title2)
                                .foregroundStyle(.primary)
                        }
                        #if os(macOS)
                            .keyboardShortcut(.rightArrow, modifiers: [])
                        #endif
                        Spacer(minLength: 10)
                        Button(action: { move(.forward) }) {
                            Image(systemName: "forward.end.fill")
                                .font(.body)
                                .foregroundStyle(.primary)
                        }
                        .disabled(!movesSession(.forward))
                        .accessibilityLabel("Next")
                    }
                    .padding(.vertical, 9)
                    .padding(.horizontal, 14)
                    .glassEffect(in: Capsule())

                    Spacer(minLength: 0)

                    PlaybackTimeScope {
                        Button {
                            showsRemainingTime.toggle()
                        } label: {
                            Text(timerText)
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                                .padding(.horizontal, 6)
                                .frame(width: 64, height: 44)
                                .contentShape(Capsule())
                        }
                        .glassEffect(in: Capsule())
                        .accessibilityLabel(showsRemainingTime ? "Remaining time" : "Elapsed time")
                        .accessibilityValue(Text(timerText))
                    }
                }
                .padding(.horizontal, 16)
            }

            Button(action: viewModel.togglePlayback) {
                Image(systemName: viewModel.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(.primary)
            }
            #if os(macOS)
                .keyboardShortcut(.space, modifiers: [])
            #endif
        }
        .buttonStyle(.plain)
        .padding(.bottom, 8)
    }

    /// Stands in for the player bar until the entry has audio. Stays while another entry is being
    /// generated: alignment doesn't depend on speech generation.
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
        .disabled(entry.body.isEmpty)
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
        if let tokensData = entry.tokens {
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
        guard showsRemainingTime else { return formatTimer(viewModel.currentTime) }
        guard let duration = viewModel.duration else { return "–:––" }
        let remaining = max(0, duration - viewModel.currentTime)
        return "−" + formatTimer(remaining.rounded(.up))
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
