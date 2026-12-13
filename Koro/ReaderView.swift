import SwiftUI
import SwiftData

enum ReaderTheme: String, CaseIterable, Identifiable {
    case system = "System"
    case soft = "Soft"
    case dim = "Dim"

    var id: String { self.rawValue }

    var color: Color {
        switch self {
        #if os(macOS)
        case .system: return Color(nsColor: .textBackgroundColor)
        case .soft: return Color(nsColor: .windowBackgroundColor)
        case .dim: return Color(nsColor: .underPageBackgroundColor)
        #else
        case .system: return Color(UIColor.systemBackground)
        case .soft: return Color(UIColor.secondarySystemBackground)
        case .dim: return Color(UIColor.tertiarySystemBackground)
        #endif
        }
    }
}

/// Token-only sync can change ranges without changing the recording or encoded size.
private struct AudioIdentity: Equatable {
    let url: URL?
    let tokens: Data?
    let audioHash: String?
}

struct ReaderView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var modelContext
    @Bindable var entry: Entry
    @StateObject private var viewModel: PlaybackViewModel
    @ObservedObject private var ttsService = TTSService.shared

    /// Where to position playback on open (e.g. a note tapped in the global Notes screen).
    private let startRange: NSRange?

    @Query private var notes: [Note]
    @State private var showingNotes = false
    /// `startRange` applies to the first appearance only; later ones keep the listener's position.
    @State private var didApplyStartRange = false
    @State private var noteNavigationID = 0
    @State private var toast: ToastMessage?

    init(entry: Entry, startRange: NSRange? = nil) {
        self.entry = entry
        self.startRange = startRange
        _viewModel = StateObject(wrappedValue: PlaybackViewModel(entry: entry))
        let entryId = entry.id
        _notes = Query(filter: #Predicate<Note> { $0.entryId == entryId })
    }

    // Reader appearance
    @AppStorage("readerFontSize") private var fontSize: Double = 20
    @AppStorage("readerLineSpacing") private var lineSpacing: Double = 1.2
    @AppStorage("readerFontDesign") private var fontDesign: ReaderFontDesign = .standard
    @AppStorage("readerTheme") private var theme: ReaderTheme = .system
    @AppStorage("readerTextOpacity") private var textOpacity: Double = 1.0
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
        Group {
            if hasAudio {
                readyContent
            } else {
                emptyContent
            }
        }
        .background(theme.color)
        #if os(iOS)
        .ignoresSafeArea(edges: hasAudio ? .all : [])
        #endif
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
        .sheet(item: $readerSheet) { sheet in
            Group {
                switch sheet {
                case .settings:
                    SettingsView(fontSize: $fontSize, lineSpacing: $lineSpacing, fontDesign: $fontDesign, theme: $theme, textOpacity: $textOpacity, highlightColor: $highlightColor)
                case .generation:
                    generationSheet
                }
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showingNotes) {
            NavigationStack {
                NotesView(entry: entry, canSelect: { note in
                    note.range.map(viewModel.canSeek(to:)) ?? false
                }, onSelect: { note in
                    if let range = note.range {
                        navigateToNote(range)
                    }
                })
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
                if hasAudio {
                    playerBar
                }
            }
            .padding(.bottom, hasAudio ? 0 : 8)
            .animation(.spring(duration: 0.3), value: toast)
        }
        .onAppear {
            if hasAudio {
                let openAtNote = startRange != nil && !didApplyStartRange
                viewModel.setupPlayer(restorePosition: !openAtNote)
                if openAtNote, let startRange {
                    navigateToNote(startRange)
                }
                didApplyStartRange = true
            }
            viewModel.playbackRate = Float(playbackRate)
        }
        .onChange(of: playbackRate) { _, newValue in
            viewModel.playbackRate = Float(newValue)
        }
        .onChange(of: AudioIdentity(url: entry.audioFileURL, tokens: entry.tokens, audioHash: entry.audioHash)) { old, new in
            if entry.preservesAudioOnEdit, old.url == new.url, old.audioHash == new.audioHash {
                viewModel.loadTokens()
            } else {
                viewModel.audioDidChange()
            }
        }
        .onDisappear {
            if hasAudio {
                entry.lastPosition = viewModel.currentTime
                entry.lastPositionUpdatedAt = .now
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background, hasAudio {
                entry.lastPosition = viewModel.currentTime
                entry.lastPositionUpdatedAt = .now
            }
        }
    }

    // MARK: - Ready (text + player)

    private var readyContent: some View {
        TranscriptTextView(
            text: entry.body,
            activeRange: viewModel.activeRange,
            noteNavigationID: noteNavigationID,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            fontDesign: fontDesign,
            textOpacity: textOpacity,
            highlightColor: highlightColor,
            noteRanges: notes.compactMap(\.range),
            onWordTapped: viewModel.seekToWord,
            onAddNote: addNote
        )
    }

    private func navigateToNote(_ range: NSRange) {
        viewModel.seek(to: range, autoplay: false)
        // A paused reader can navigate to the same word more than once.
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

    private var playerBar: some View {
        ZStack {
            GlassEffectContainer {
                HStack(spacing: 6) {
                    Button(action: { showingPlayerSettings = true }) {
                        Image(systemName: "ellipsis")
                            .font(.title2)
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .glassEffect(in: Circle())
                    .frame(width: 76, alignment: .leading)

                    Spacer(minLength: 0)

                    HStack(spacing: 0) {
                        Button(action: { viewModel.skip(by: -Double(skipSeconds)) }) {
                            Image(systemName: "gobackward.\(skipSeconds)")
                                .font(.title2)
                                .foregroundStyle(.white)
                        }
                        Spacer(minLength: 56)
                            .frame(maxWidth: 140)
                        Button(action: { viewModel.skip(by: Double(skipSeconds)) }) {
                            Image(systemName: "goforward.\(skipSeconds)")
                                .font(.title2)
                                .foregroundStyle(.white)
                        }
                    }
                    .padding(.vertical, 9)
                    .padding(.horizontal, 14)
                    .glassEffect(in: Capsule())

                    Spacer(minLength: 0)

                    Button {
                        showsRemainingTime.toggle()
                    } label: {
                        Text(timerText)
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                            .padding(.horizontal, 6)
                            .frame(width: 76, height: 44)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(in: Capsule())
                    .accessibilityLabel(showsRemainingTime ? "Remaining time" : "Elapsed time")
                    .accessibilityValue(Text(timerText))
                }
                .padding(.horizontal, 16)
            }

            Button(action: viewModel.togglePlayback) {
                Image(systemName: viewModel.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(.white)
            }
            #if os(macOS)
            .keyboardShortcut(.space, modifiers: [])
            #endif
        }
        #if os(macOS)
        .buttonStyle(.plain)
        #endif
        .padding(.bottom, 8)
    }

    // MARK: - Empty / Generating

    private var emptyContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            ScrollView {
                Text(LocalizedStringKey(entry.body))
                    .font(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding()
            }
            .background(Color.secondary.opacity(0.05))
            .cornerRadius(12)

            if !ttsService.isGenerating {
                HStack {
                    Spacer()
                    Button {
                        readerSheet = .generation
                    } label: {
                        Label("Generate Audio", systemImage: "waveform.badge.plus")
                    }
                    Button {
                        showingAlignmentSheet = true
                    } label: {
                        Label("Align", systemImage: "waveform")
                    }
                    Spacer()
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .disabled(entry.body.isEmpty)
            }

            if let error = errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundColor(.red)
                    .font(.caption)
                    .textSelection(.enabled)
            }

            if isExporting {
                HStack {
                    ProgressView().padding(.trailing, 8)
                    Text("Preparing archive…")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .padding()
                .frame(maxWidth: .infinity)
                .background(Color.secondary.opacity(0.1))
                .cornerRadius(12)
            }
        }
        .padding()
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
                    Button(ttsService.availableVoices.isEmpty ? "Loading…" : "Start") {
                        readerSheet = nil
                        generateAudio()
                    }
                    .disabled(!ttsService.canGenerate)
                }
            }
        }
    }

    // MARK: - Actions

    private func generateAudio() {
        errorMessage = nil
        Task {
            do {
                try await ttsService.generateAudio(for: entry,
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
            "tokens_filename": tokensFileName ?? ""
        ]
        if let manifestData = try? JSONSerialization.data(withJSONObject: manifest, options: .prettyPrinted) {
            let manifestURL = folderURL.appendingPathComponent("manifest.json")
            try? manifestData.write(to: manifestURL)
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let coordinator = NSFileCoordinator()
            var coordinatorError: NSError?
            let fm = FileManager.default
            coordinator.coordinate(readingItemAt: folderURL, options: .forUploading, error: &coordinatorError) { zipURL in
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
    @Binding var theme: ReaderTheme
    @Binding var textOpacity: Double
    @Binding var highlightColor: HighlightColor

    var body: some View {
        NavigationStack {
            Form {
                Section("Theme") {
                    Picker("Background", selection: $theme) {
                        ForEach(ReaderTheme.allCases) { t in
                            Text(t.rawValue).tag(t)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("Highlight Color", selection: $highlightColor) {
                        ForEach(HighlightColor.allCases) { color in
                            Text(color.rawValue).tag(color)
                        }
                    }
                }

                Section("Typography") {
                    Picker("Font Style", selection: $fontDesign) {
                        ForEach(ReaderFontDesign.allCases) { design in
                            Text(design.rawValue).tag(design)
                        }
                    }
                }

                Section("Text Settings") {
                    #if os(macOS)
                    Slider(value: $fontSize, in: 14...32, step: 1) {
                        Text("Font Size")
                    }
                    LabeledContent("Text Opacity") {
                        HStack {
                            Slider(value: $textOpacity, in: 0.3...1.0, step: 0.05) {
                                Text("Text Opacity")
                            }
                            .labelsHidden()
                            .accessibilityLabel("Text Opacity")
                            .accessibilityValue(Text(textOpacity, format: .percent.precision(.fractionLength(0))))
                            Text(textOpacity, format: .percent.precision(.fractionLength(0)))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 36, alignment: .trailing)
                                .accessibilityHidden(true)
                        }
                        .accessibilityElement(children: .contain)
                    }
                    LabeledContent("Line Spacing") {
                        HStack {
                            Slider(value: $lineSpacing, in: 1.0...2.0, step: 0.1) {
                                Text("Line Spacing")
                            }
                            .labelsHidden()
                            .accessibilityLabel("Line Spacing")
                            .accessibilityValue(Text("\(lineSpacing, format: .number.precision(.fractionLength(1)))×"))
                            Text("\(lineSpacing, format: .number.precision(.fractionLength(1)))×")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 36, alignment: .trailing)
                                .accessibilityHidden(true)
                        }
                        .accessibilityElement(children: .contain)
                    }
                    #else
                    HStack {
                        Image(systemName: "textformat.size.smaller")
                        Slider(value: $fontSize, in: 14...32, step: 1)
                        Image(systemName: "textformat.size.larger")
                    }

                    HStack {
                        Image(systemName: "circle.lefthalf.filled")
                        Slider(value: $textOpacity, in: 0.3...1.0, step: 0.05)
                        Text("\(Int(textOpacity * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }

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
