import SwiftUI
import AVFoundation
import SwiftData
import MediaPlayer
import Combine
import MLX
import os

enum ReaderFontDesign: String, CaseIterable, Identifiable {
    case standard = "Standard"
    case serif = "Serif"
    case monospaced = "Monospaced"
    case rounded = "Rounded"
    var id: String { self.rawValue }

    var uiFontDesign: UIFontDescriptor.SystemDesign {
        switch self {
        case .standard: return .default
        case .serif: return .serif
        case .monospaced: return .monospaced
        case .rounded: return .rounded
        }
    }
}

enum ReaderTheme: String, CaseIterable, Identifiable {
    case system = "System"
    case soft = "Soft"
    case dim = "Dim"

    var id: String { self.rawValue }

    var color: Color {
        switch self {
        case .system: return Color(UIColor.systemBackground)
        case .soft: return Color(UIColor.secondarySystemBackground)
        case .dim: return Color(UIColor.tertiarySystemBackground)
        }
    }
}

enum HighlightColor: String, CaseIterable, Identifiable {
    case yellow = "Yellow"
    case blue = "Blue"
    case green = "Green"
    case pink = "Pink"
    case purple = "Purple"

    var id: String { self.rawValue }

    var uiColor: UIColor {
        switch self {
        case .yellow: return .systemYellow
        case .blue: return .systemBlue
        case .green: return .systemGreen
        case .pink: return .systemPink
        case .purple: return .systemPurple
        }
    }
}

/// Token-only sync can change ranges without changing the recording or encoded size.
private struct AudioIdentity: Equatable {
    let url: URL?
    let tokens: Data?
    let audioHash: String?
}

class PlaybackViewModel: ObservableObject {
    @Published var player: AVPlayer?
    @Published var currentTime: TimeInterval = 0
    @Published var isPlaying = false
    @Published var activeRange: NSRange?
    @Published var wordTokens: [WordToken] = []

    private var timeObserver: Any?
    private let entry: Entry
    /// Target of the latest explicit seek. Until the player reports a time near it, the periodic
    /// observer must not overwrite the seek's highlight with the pre-seek time. Tracked through
    /// the observer rather than a seek completion handler: a completion-handler seek on an item
    /// that isn't `.readyToPlay` yet (right after `setupPlayer`) raises an exception.
    private var seekTarget: TimeInterval?
    private var seekDeadline = Date.distantPast
    /// Identifies this player to `AudioSessionController` (unique, unlike `ObjectIdentifier`).
    private let audioSessionToken = UUID()
    private var interruptionObserver: NSObjectProtocol?
    private var resumeAfterInterruption = false
    /// Targets this view model added to the shared `MPRemoteCommandCenter`.
    private var remoteCommandTargets: [(MPRemoteCommand, Any)] = []
    /// The view model whose handlers the lock-screen controls and Now Playing info currently belong to.
    private static weak var remoteCommandOwner: PlaybackViewModel?
    /// Every live view model, so controls can be handed to one still playing when the owner goes away.
    private static let liveModels = NSHashTable<PlaybackViewModel>.weakObjects()
    private var endObserver: NSObjectProtocol?
    /// File the current `player` was built from, to tell a re-appearance from new audio.
    private var loadedAudioURL: URL?
    /// Tokens the current `player` was built with; same file name + same tokens = same audio.
    private var loadedTokens: Data?

    init(entry: Entry) {
        self.entry = entry
        loadTokens()
        Self.liveModels.add(self)
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            guard let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
            let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            MainActor.assumeIsolated { self?.handleInterruption(rawType: rawType, rawOptions: rawOptions) }
        }
    }

    isolated deinit {
        player?.pause()
        if let observer = timeObserver {
            player?.removeTimeObserver(observer)
        }
        // Only our own targets: another reader may already own the shared command center.
        for (command, target) in remoteCommandTargets {
            command.removeTarget(target)
        }
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        let token = audioSessionToken
        Task { @MainActor in
            AudioSessionController.shared.release(token)
            PlaybackViewModel.reassignRemoteCommands()
        }
    }

    func loadTokens() {
        loadedTokens = entry.tokens
        defer {
            if player != nil { updateHighlight(at: currentTime) }
        }
        guard let data = loadedTokens else {
            wordTokens = []
            return
        }
        let decoder = JSONDecoder()
        do {
            let decoded = try decoder.decode([WordToken].self, from: data)
            self.wordTokens = decoded
        } catch {
            wordTokens = []
            print("❌ ReaderView: Failed to decode tokens: \(error)")
        }
    }

    /// Builds the player for the entry's current audio. If a player for the same audio (same file and
    /// tokens) already exists it's kept, with its playback — e.g. back from Notes.
    /// - Parameter restorePosition: seek to `entry.lastPosition`; pass false when the caller
    ///   positions playback itself (e.g. opening at a note) or the audio is new.
    func setupPlayer(restorePosition: Bool = true) {
        guard let savedURL = entry.audioFileURL else { return }

        // Reconstruct the URL to handle iOS Sandbox path changes across app launches
        let fileManager = FileManager.default
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let currentURL = documentsURL.appendingPathComponent(savedURL.lastPathComponent)

        if player != nil, loadedAudioURL == currentURL, loadedTokens == entry.tokens { return }
        teardownPlayer()
        wordTokens = []
        loadTokens()

        if !fileManager.fileExists(atPath: currentURL.path) {
            print("❌ Audio file NOT found at: \(currentURL.path)")
            resignRemoteCommands()
            return
        }

        let playerItem = AVPlayerItem(url: currentURL)
        let player = AVPlayer(playerItem: playerItem)
        self.player = player
        loadedAudioURL = currentURL
        loadedTokens = entry.tokens

        if restorePosition, let lastPos = entry.lastPosition, lastPos > 0 {
            player.seek(to: CMTime(seconds: lastPos, preferredTimescale: 600))
            currentTime = lastPos
        }

        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.05, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                if let target = self.seekTarget {
                    // Ignore stale pre-seek times; give up waiting after the deadline.
                    guard abs(time.seconds - target) < 0.25 || Date() > self.seekDeadline else { return }
                    self.seekTarget = nil
                }
                self.currentTime = time.seconds
                self.updateHighlight(at: time.seconds)
                self.updateNowPlayingPlaybackValues()
            }
        }

        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: playerItem, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isPlaying = false
                self?.player?.seek(to: .zero)
                self?.currentTime = 0
                self?.activeRange = nil
                self?.updateNowPlayingInfo()
            }
        }

        // Take the lock-screen/headphone controls unless another reader is playing (another window
        // on iPad/Mac): merely opening a reader must not steal them from audio that's running.
        if !(Self.remoteCommandOwner?.isPlaying ?? false) {
            claimRemoteCommands()
        }
        updateNowPlayingInfo()
    }

    /// The entry's audio changed underneath us: regenerated (same file name, new tokens), replaced by
    /// sync, or removed by a text edit. Rebuild the player, or tear everything down if there's no audio.
    /// New audio starts from the beginning: positions in the old audio don't map onto it.
    func audioDidChange() {
        if entry.audioFileURL == nil {
            teardownPlayer()
            wordTokens = []
            resignRemoteCommands()
        } else {
            setupPlayer(restorePosition: false)
        }
    }

    private func teardownPlayer() {
        player?.pause()
        if let timeObserver {
            player?.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        player = nil
        loadedAudioURL = nil
        loadedTokens = nil
        if isPlaying {
            isPlaying = false
        }
        currentTime = 0
        activeRange = nil
        seekTarget = nil
        resumeAfterInterruption = false
        AudioSessionController.shared.release(audioSessionToken)
    }

    var playbackRate: Float = 1.0 {
        didSet {
            if isPlaying { player?.rate = playbackRate }
            updateNowPlayingInfo()
        }
    }

    func togglePlayback() {
        if isPlaying {
            player?.pause()
        } else {
            let activation = AudioSessionController.shared.acquire(audioSessionToken)
            claimRemoteCommands()
            player?.play()
            player?.rate = playbackRate
            Task { [weak self] in
                let activated = await activation.value
                self?.reconcileAfterActivation(activated: activated)
            }
        }
        isPlaying.toggle()
        updateNowPlayingInfo()
    }

    /// Playback starts before session activation finishes (to keep the tap instant). Once it has:
    /// on failure, show the player as paused; on success, restart the player if a deactivation
    /// that was already in flight stopped it in the meantime.
    private func reconcileAfterActivation(activated: Bool) {
        guard isPlaying, let player else { return }
        if !activated {
            player.pause()
            isPlaying = false
            updateNowPlayingInfo()
        } else if player.rate == 0 {
            player.play()
            player.rate = playbackRate
        }
    }

    /// Calls and Siri pause the player and deactivate the session; keep `isPlaying` truthful so the
    /// next Play tap re-acquires the session, and resume when the system says it's appropriate.
    private func handleInterruption(rawType: UInt, rawOptions: UInt) {
        guard let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began:
            resumeAfterInterruption = isPlaying
            if isPlaying {
                isPlaying = false
                updateNowPlayingInfo()
            }
        case .ended:
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume)
            if resumeAfterInterruption && shouldResume && !isPlaying {
                togglePlayback()
            }
            resumeAfterInterruption = false
        @unknown default:
            break
        }
    }

    func skip(by seconds: TimeInterval) {
        let newTime = max(0, currentTime + seconds)
        player?.seek(to: CMTime(seconds: newTime, preferredTimescale: 600))
        updateNowPlayingInfo()
    }

    func seekToWord(at nsRange: NSRange) {
        seek(to: nsRange, autoplay: true)
    }

    /// Whether `nsRange` covers at least one spoken word (a quote of only punctuation doesn't).
    func canSeek(to nsRange: NSRange) -> Bool {
        player != nil && wordTokens.contains { NSIntersectionRange($0.nsRange, nsRange).length > 0 }
    }

    /// Seeks to the first word overlapping `nsRange` and highlights it immediately (even while paused).
    func seek(to nsRange: NSRange, autoplay: Bool) {
        guard let token = wordTokens.first(where: { NSIntersectionRange($0.nsRange, nsRange).length > 0 }) else { return }
        guard let player else { return }
        seekTarget = token.startTime
        seekDeadline = Date().addingTimeInterval(2)
        player.seek(to: CMTime(seconds: token.startTime, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = token.startTime
        activeRange = token.nsRange
        if autoplay && !isPlaying {
            togglePlayback()
        }
    }

    private func updateHighlight(at time: TimeInterval) {
        let token = wordTokens.first { $0.startTime <= time && time < $0.endTime }
        if let token = token {
            if activeRange != token.nsRange {
                activeRange = token.nsRange
            }
        } else {
            activeRange = nil
        }
    }

    // MARK: - Now Playing & Remote Command Center

    /// Makes this view model the sole handler of the lock-screen controls. Called when it starts
    /// playing (so the reader that's actually playing always owns them), when its player is set up
    /// and no other reader is playing, and by `reassignRemoteCommands` when the owner goes away.
    private func claimRemoteCommands() {
        guard Self.remoteCommandOwner !== self else { return }
        Self.remoteCommandOwner = self

        let commandCenter = MPRemoteCommandCenter.shared()
        let commands: [MPRemoteCommand] = [
            commandCenter.playCommand, commandCenter.pauseCommand,
            commandCenter.skipForwardCommand, commandCenter.skipBackwardCommand,
        ]
        // Drop every target, the previous owner's included, so one press never drives two players.
        // Its deinit then removes only its own (already gone) targets — harmless.
        for command in commands {
            command.removeTarget(nil)
        }
        remoteCommandTargets.removeAll()

        commandCenter.playCommand.isEnabled = true
        addRemoteTarget(commandCenter.playCommand) { [weak self] _ in
            guard let self = self else { return .commandFailed }
            if !self.isPlaying {
                self.togglePlayback()
                return .success
            }
            return .commandFailed
        }

        commandCenter.pauseCommand.isEnabled = true
        addRemoteTarget(commandCenter.pauseCommand) { [weak self] _ in
            guard let self = self else { return .commandFailed }
            if self.isPlaying {
                self.togglePlayback()
                return .success
            }
            return .commandFailed
        }

        commandCenter.skipForwardCommand.isEnabled = true
        commandCenter.skipForwardCommand.preferredIntervals = [10]
        addRemoteTarget(commandCenter.skipForwardCommand) { [weak self] _ in
            self?.skip(by: 10)
            return .success
        }

        commandCenter.skipBackwardCommand.isEnabled = true
        commandCenter.skipBackwardCommand.preferredIntervals = [10]
        addRemoteTarget(commandCenter.skipBackwardCommand) { [weak self] _ in
            self?.skip(by: -10)
            return .success
        }
    }

    /// After the owner went away: hand the controls to a reader that's still playing, or clear the
    /// lock screen so it doesn't show a closed entry with dead buttons.
    private static func reassignRemoteCommands() {
        guard remoteCommandOwner == nil else { return }
        let candidates = liveModels.allObjects.filter { $0.player != nil }
        if let next = candidates.first(where: { $0.isPlaying }) ?? candidates.first {
            next.claimRemoteCommands()
            next.updateNowPlayingInfo()
            return
        }
        let commandCenter = MPRemoteCommandCenter.shared()
        for command in [commandCenter.playCommand, commandCenter.pauseCommand,
                        commandCenter.skipForwardCommand, commandCenter.skipBackwardCommand] {
            command.removeTarget(nil)
            command.isEnabled = false
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    /// Gives up the controls (this reader no longer has audio) and hands them on.
    private func resignRemoteCommands() {
        guard Self.remoteCommandOwner === self else { return }
        Self.remoteCommandOwner = nil
        for (command, target) in remoteCommandTargets {
            command.removeTarget(target)
        }
        remoteCommandTargets.removeAll()
        Self.reassignRemoteCommands()
    }

    private func addRemoteTarget(
        _ command: MPRemoteCommand,
        handler: @escaping (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus
    ) {
        remoteCommandTargets.append((command, command.addTarget(handler: handler)))
    }

    private func updateNowPlayingInfo() {
        guard Self.remoteCommandOwner === self else { return }
        var nowPlayingInfo = [String: Any]()
        nowPlayingInfo[MPMediaItemPropertyTitle] = entry.title
        nowPlayingInfo[MPMediaItemPropertyArtist] = entry.folder?.name ?? "Koro"

        if let duration = player?.currentItem?.duration.seconds, !duration.isNaN {
            nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = duration
        }

        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? Double(playbackRate) : 0.0

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
    }

    private func updateNowPlayingPlaybackValues() {
        guard Self.remoteCommandOwner === self,
              var nowPlayingInfo = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }

        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? Double(playbackRate) : 0.0

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
    }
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
    @State private var showingSettings = false

    // Player settings
    @AppStorage("playerPlaybackRate") private var playbackRate: Double = 1.0
    @AppStorage("playerSkipSeconds") private var skipSeconds: Int = 10
    @State private var showingPlayerSettings = false

    // Generation
    @AppStorage("lastSelectedVoice") private var selectedVoice = "af_heart"
    @AppStorage("lastSelectedSpeed") private var selectedSpeed: Double = 1.0
    @AppStorage("ttsBaseChunkSize") private var ttsBaseChunkSize: Int = 300
    @AppStorage("mlxMemoryLimit") private var mlxMemoryLimit: Int = 900
    @AppStorage("mlxCacheLimit") private var mlxCacheLimit: Int = 50
    @State private var showingGenerationSheet = false
    @State private var errorMessage: String?

    // Edit / share
    @State private var showingEditSheet = false
    @State private var isSharing = false
    @State private var exportItems: [URL] = []
    @State private var isExporting = false

    private var hasAudio: Bool { entry.audioFileURL != nil }

    private var chunkEffectiveLabel: String {
        let raw = Int(Double(ttsBaseChunkSize) * selectedSpeed)
        let effectiveChars = min(500, max(50, raw))
        let estTokens = Int(Double(effectiveChars) / 1.2)
        return "Effective: ~\(effectiveChars) chars / ~\(estTokens) phoneme tokens\n(goldilocks 100-200, max 510)"
    }

    var body: some View {
        Group {
            if hasAudio {
                readyContent
            } else {
                emptyContent
            }
        }
        .background(theme.color)
        .ignoresSafeArea(edges: hasAudio ? .all : [])
        .navigationTitle(entry.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                HStack {
                    Button(action: { showingNotes = true }) {
                        Image(systemName: "note.text")
                    }

                    Button(action: { showingSettings = true }) {
                        Image(systemName: "textformat.size")
                    }

                    Menu {
                        Button {
                            showingEditSheet = true
                        } label: {
                            Label("Edit Text", systemImage: "pencil")
                        }

                        if hasAudio {
                            Button {
                                showingGenerationSheet = true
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
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }

        }
        .sheet(isPresented: $showingSettings) {
            SettingsView(fontSize: $fontSize, lineSpacing: $lineSpacing, fontDesign: $fontDesign, theme: $theme, textOpacity: $textOpacity, highlightColor: $highlightColor)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showingNotes) {
            NavigationStack {
                NotesView(entry: entry, canSelect: { note in
                    note.range.map(viewModel.canSeek(to:)) ?? false
                }, onSelect: { note in
                    if let range = note.range {
                        viewModel.seek(to: range, autoplay: false)
                    }
                })
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showingEditSheet) {
            NavigationStack {
                EntryEditView(entry: entry)
            }
        }
        .sheet(isPresented: $showingGenerationSheet) {
            generationSheet
                .presentationDetents([.medium, .large])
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
                    generationProgress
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
                    viewModel.seek(to: startRange, autoplay: false)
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

    private func addNote(range: NSRange, quote: String) {
        let note = Note(entryId: entry.id, quote: quote, range: range)
        note.markAsUpdated()
        modelContext.insert(note)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        toast = ToastMessage("Added to Notes")
    }

    private var playerBar: some View {
        ZStack {
            GlassEffectContainer {
                HStack {
                    Button(action: { showingPlayerSettings = true }) {
                        Image(systemName: "ellipsis")
                            .font(.title2)
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                    }
                    .glassEffect(in: Circle())

                    Spacer()

                    HStack(spacing: 140) {
                        Button(action: { viewModel.skip(by: -Double(skipSeconds)) }) {
                            Image(systemName: "gobackward.\(skipSeconds)")
                                .font(.title2)
                                .foregroundStyle(.white)
                        }
                        Button(action: { viewModel.skip(by: Double(skipSeconds)) }) {
                            Image(systemName: "goforward.\(skipSeconds)")
                                .font(.title2)
                                .foregroundStyle(.white)
                        }
                    }
                    .padding(.vertical, 9)
                    .padding(.horizontal, 28)
                    .glassEffect(in: Capsule())

                    Spacer()

                    Text(formatTimer(viewModel.currentTime))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .glassEffect(in: Circle())
                }
                .padding(.horizontal, 16)
            }

            Button(action: viewModel.togglePlayback) {
                Image(systemName: viewModel.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(.white)
            }
        }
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
                        showingGenerationSheet = true
                    } label: {
                        Label("Generate Audio", systemImage: "waveform.badge.plus")
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .disabled(entry.body.isEmpty)
                    Spacer()
                }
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

    private var generationProgress: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("Generating Audio…", systemImage: "waveform")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                Spacer()
                if let eta = ttsService.estimatedTimeRemaining {
                    Text("\(formatTime(eta)) left")
                        .font(.footnote.monospacedDigit())
                        .foregroundColor(.secondary)
                    Text("•")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Text("\(Int(ttsService.progress * 100))%")
                    .font(.footnote.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            ProgressView(value: ttsService.progress)
                .progressViewStyle(.linear)
                .tint(.accentColor)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Generation sheet

    private var generationSheet: some View {
        NavigationStack {
            Form {
                Section("Voice") {
                    Picker("Select Voice", selection: $selectedVoice) {
                        if ttsService.availableVoices.isEmpty {
                            Text("Loading voices…").tag("af_heart")
                        } else {
                            ForEach(ttsService.availableVoices) { voice in
                                Text(voice.displayName).tag(voice.id)
                            }
                        }
                    }
                    .pickerStyle(.menu)
                }

                Section("Speed: \(String(format: "%.1f", selectedSpeed))x") {
                    Slider(value: $selectedSpeed, in: 0.5...2.0, step: 0.1)
                }

                Section(header: Text("Advanced (TTS & Memory)"),
                        footer: Text("Lower chunk size if you experience memory issues. Higher GPU limits improve speed but may cause crashes.")) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Base Chunk Size")
                            Spacer()
                            Text("\(ttsBaseChunkSize) chars").foregroundColor(.secondary)
                        }
                        Slider(value: Binding(get: { Double(ttsBaseChunkSize) },
                                              set: { ttsBaseChunkSize = Int($0) }),
                               in: 100...500, step: 10)
                        Text(chunkEffectiveLabel)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    VStack(alignment: .leading) {
                        HStack {
                            Text("GPU Memory")
                            Spacer()
                            Text("\(mlxMemoryLimit) MB").foregroundColor(.secondary)
                        }
                        Slider(value: Binding(get: { Double(mlxMemoryLimit) },
                                              set: {
                                                  mlxMemoryLimit = Int($0)
                                                  GPU.set(memoryLimit: mlxMemoryLimit * 1024 * 1024)
                                              }),
                               in: 200...4000, step: 100)
                    }
                    VStack(alignment: .leading) {
                        HStack {
                            Text("GPU Cache")
                            Spacer()
                            Text("\(mlxCacheLimit) MB").foregroundColor(.secondary)
                        }
                        Slider(value: Binding(get: { Double(mlxCacheLimit) },
                                              set: {
                                                  mlxCacheLimit = Int($0)
                                                  GPU.set(cacheLimit: mlxCacheLimit * 1024 * 1024)
                                              }),
                               in: 10...500, step: 10)
                    }
                    Button("Reset to Defaults") {
                        ttsBaseChunkSize = 300
                        mlxMemoryLimit = 900
                        mlxCacheLimit = 50
                        GPU.set(memoryLimit: 900 * 1024 * 1024)
                        GPU.set(cacheLimit: 50 * 1024 * 1024)
                    }
                    .foregroundColor(.red)
                }
            }
            .navigationTitle("Generation Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showingGenerationSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(ttsService.isReady ? "Start" : "Loading…") {
                        showingGenerationSheet = false
                        generateAudio()
                    }
                    .disabled(!ttsService.isReady)
                }
            }
            .onChange(of: ttsService.availableVoices) { _, newValue in
                if !newValue.isEmpty && !newValue.contains(where: { $0.id == selectedVoice }) {
                    if let first = newValue.first { selectedVoice = first.id }
                }
            }
            .onAppear {
                Task { await ttsService.prepareEngine() }
                if !ttsService.availableVoices.isEmpty &&
                    !ttsService.availableVoices.contains(where: { $0.id == selectedVoice }) {
                    selectedVoice = ttsService.availableVoices.first!.id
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

    private func formatTime(_ seconds: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: seconds) ?? ""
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
                }
            }
            .navigationTitle("Reader Settings")
            .navigationBarTitleDisplayMode(.inline)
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
                Section("Playback Speed") {
                    Picker("Speed", selection: $playbackRate) {
                        ForEach(rates, id: \.self) { r in
                            Text(String(format: "%g×", r)).tag(r)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section("Skip Interval") {
                    Picker("Seconds", selection: $skipSeconds) {
                        ForEach(skipOptions, id: \.self) { s in
                            Text("\(s)s").tag(s)
                        }
                    }
                    .pickerStyle(.segmented)
                }
            }
            .navigationTitle("Player")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

struct TranscriptTextView: UIViewRepresentable {
    let text: String
    var activeRange: NSRange?
    let fontSize: Double
    let lineSpacing: Double
    let fontDesign: ReaderFontDesign
    let textOpacity: Double
    let highlightColor: HighlightColor
    /// Ranges of saved notes, drawn underlined.
    var noteRanges: [NSRange] = []
    var onWordTapped: (NSRange) -> Void
    /// Called from the selection menu with the selected range (displayed-text offsets) and its text.
    var onAddNote: (NSRange, String) -> Void = { _, _ in }

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView(usingTextLayoutManager: true)
        textView.isEditable = false
        textView.isSelectable = true
        textView.backgroundColor = .clear

        textView.clipsToBounds = false
        textView.showsVerticalScrollIndicator = true
        textView.contentInsetAdjustmentBehavior = .always

        // Bottom inset = room for the player controls overlaid at the bottom.
        // Keep it small: UIKit treats the inset as covered area, and selection
        // auto-scroll kicks in as soon as the finger reaches it (a 400pt inset made
        // that happen from the middle of the screen).
        textView.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: 80, right: 0)
        textView.textContainerInset = UIEdgeInsets(top: 10, left: 20, bottom: 0, right: 20)

        textView.delegate = context.coordinator

        let tapGesture = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        textView.addGestureRecognizer(tapGesture)

        // Passive observer: reports finger down/up without affecting other gestures.
        let touchObserver = TouchObserverGestureRecognizer { [weak coordinator = context.coordinator] isDown in
            guard let coordinator else { return }
            coordinator.isTouching = isDown
            coordinator.lastUserInteraction = Date()
        }
        touchObserver.delegate = context.coordinator
        textView.addGestureRecognizer(touchObserver)

        return textView
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self

        // Check if visual settings changed
        let settingsChanged = coordinator.lastFontSize != fontSize ||
                              coordinator.lastLineSpacing != lineSpacing ||
                              coordinator.lastFontDesign != fontDesign ||
                              coordinator.lastTextOpacity != textOpacity ||
                              coordinator.lastText != text

        if settingsChanged {
            uiView.attributedText = MarkdownTextHelper.attributedString(
                from: text,
                fontSize: fontSize,
                fontDesign: fontDesign,
                lineSpacing: lineSpacing,
                textOpacity: textOpacity
            )

            coordinator.lastFontSize = fontSize
            coordinator.lastLineSpacing = lineSpacing
            coordinator.lastFontDesign = fontDesign
            coordinator.lastTextOpacity = textOpacity
            coordinator.lastText = text
            // Reset active range and note underlines so they get re-applied
            coordinator.lastActiveRange = nil
            coordinator.lastNoteRanges = nil
        }

        // Note underlines: a different attribute from the active-word background, so the two never clash.
        // Only the ranges that changed are touched: a full-text attribute edit makes TextKit 2
        // re-lay out the whole document (scroll jumps) and can drop a selection in progress.
        if coordinator.lastNoteRanges != noteRanges || coordinator.lastHighlightColor != highlightColor {
            let storage = uiView.textStorage
            let fits = { (r: NSRange) in NSMaxRange(r) <= storage.length }
            let old = Set(coordinator.lastNoteRanges ?? [])
            let new = Set(noteRanges)
            let colorChanged = coordinator.lastHighlightColor != highlightColor
            let removed = colorChanged ? old : old.subtracting(new)
            // Re-add removed-range overlaps too: removing one note's underline must not erase another's.
            let toAdd = colorChanged ? new : new.filter { r in
                !old.contains(r) || removed.contains { NSIntersectionRange($0, r).length > 0 }
            }
            if !removed.isEmpty || !toAdd.isEmpty {
                storage.beginEditing()
                for range in removed where fits(range) {
                    storage.removeAttribute(.underlineStyle, range: range)
                    storage.removeAttribute(.underlineColor, range: range)
                }
                for range in toAdd where fits(range) {
                    storage.addAttributes([
                        .underlineStyle: NSUnderlineStyle.thick.rawValue,
                        .underlineColor: highlightColor.uiColor.withAlphaComponent(0.7)
                    ], range: range)
                }
                storage.endEditing()
            }
            coordinator.lastNoteRanges = noteRanges
        }

        // Handle highlight updates without resetting the entire text view
        if coordinator.lastActiveRange != activeRange || coordinator.lastHighlightColor != highlightColor {
            let storage = uiView.textStorage

            // 1. Remove old highlight
            if let oldRange = coordinator.lastActiveRange, oldRange.location + oldRange.length <= storage.length {
                storage.removeAttribute(.backgroundColor, range: oldRange)
            }

            // 2. Apply new highlight
            if let range = activeRange, range.location + range.length <= storage.length {
                storage.addAttribute(.backgroundColor, value: highlightColor.uiColor.withAlphaComponent(0.4), range: range)

                // 3. Scroll if needed (auto-center logic).
                // Never auto-scroll while a finger is on the text (e.g. mid-selection);
                // after it lifts, wait the usual 3 s grace period.
                let now = Date()
                if !coordinator.isTouching,
                   now.timeIntervalSince(coordinator.lastUserInteraction) > 3.0 {
                    scrollToRange(range, in: uiView)
                }
            }

            coordinator.lastActiveRange = activeRange
            coordinator.lastHighlightColor = highlightColor
        }
    }

    private func scrollToRange(_ range: NSRange, in textView: UITextView) {
        guard let layoutManager = textView.textLayoutManager,
              let textContentManager = layoutManager.textContentManager else { return }

        guard let start = textContentManager.location(textContentManager.documentRange.location, offsetBy: range.location),
              let end = textContentManager.location(start, offsetBy: range.length),
              let textRange = NSTextRange(location: start, end: end) else { return }

        // CRITICAL FIX: Ensure layout is computed from the beginning to the current word.
        // TextKit 2 uses estimated heights for fragments that haven't been laid out yet.
        // Custom lineSpacing (lineHeightMultiple) often causes these estimates to be wrong,
        // leading to accumulated drift as we move further into a large text.
        if let headRange = NSTextRange(location: textContentManager.documentRange.location, end: end) {
            layoutManager.ensureLayout(for: headRange)
        }

        var wordRect = CGRect.null

        // Find the precise rect of the word segment
        layoutManager.enumerateTextSegments(in: textRange, type: .standard, options: []) { range, rect, _, _ in
            wordRect = rect
            return false // We just need the first segment of the word
        }

        guard !wordRect.isNull else { return }

        // Calculate target offset:
        // wordRect.origin.y is relative to the text layout
        // We add textContainerInset.top because contentOffset starts from the top of the view
        let wordYInTextView = wordRect.origin.y + textView.textContainerInset.top
        let targetY = wordYInTextView - (textView.bounds.height / 3.0)

        // Clamp the scroll to prevent bounce-back issues at the very top.
        // We use adjustedContentInset because contentInsetAdjustmentBehavior is .always,
        // which accounts for the safe area (navigation bar, etc.)
        let minOffset = -textView.adjustedContentInset.top
        let maxOffset = textView.contentSize.height - textView.bounds.height + textView.adjustedContentInset.bottom
        let clampedY = max(minOffset, min(targetY, maxOffset))

        UIView.animate(withDuration: 0.6, delay: 0, options: [.allowUserInteraction, .curveEaseOut], animations: {
            textView.contentOffset = CGPoint(x: 0, y: clampedY)
        })
    }
    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var parent: TranscriptTextView
        var lastUserInteraction = Date.distantPast
        /// True while at least one finger is on the text view; suppresses auto-scroll.
        var isTouching = false

        // State tracking to optimize updates
        var lastFontSize: Double?
        var lastLineSpacing: Double?
        var lastFontDesign: ReaderFontDesign?
        var lastTextOpacity: Double?
        var lastText: String?
        var lastActiveRange: NSRange?
        var lastHighlightColor: HighlightColor?
        var lastNoteRanges: [NSRange]?

        init(_ parent: TranscriptTextView) {
            self.parent = parent
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let textView = gesture.view as? UITextView else { return }

            if textView.selectedRange.length > 0 {
                textView.selectedTextRange = nil
                return
            }

            let point = gesture.location(in: textView)

            // Final Pure TextKit 2 hit-testing implementation
            guard let layoutManager = textView.textLayoutManager,
                  let textContentManager = layoutManager.textContentManager else { return }

            // 1. Adjust point for container insets
            let adjustedPoint = CGPoint(x: point.x - textView.textContainerInset.left,
                                        y: point.y - textView.textContainerInset.top)

            // 2. Use the documented TextKit 2 API for semantic word selection
            let navigation = layoutManager.textSelectionNavigation
            guard let selection = navigation.textSelection(for: .word,
                                                           enclosing: adjustedPoint,
                                                           inContainerAt: textContentManager.documentRange.location),
                  let textRange = selection.textRanges.first else {
                return
            }

            // 3. Convert NSTextRange to NSRange
            let startOffset = textContentManager.offset(from: textContentManager.documentRange.location, to: textRange.location)
            let endOffset = textContentManager.offset(from: textContentManager.documentRange.location, to: textRange.endLocation)
            let nsRange = NSRange(location: startOffset, length: endOffset - startOffset)

            lastUserInteraction = Date()
            parent.onWordTapped(nsRange)
        }


        // Selection menu: add "Add to Notes" alongside the system actions (Copy, Look Up, Translate, …).
        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange,
                      suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard range.length > 0 else { return nil }
            let addNote = UIAction(title: "Add to Notes", image: UIImage(systemName: "note.text.badge.plus")) { [weak self, weak textView] _ in
                guard let self, let textView else { return }
                let text = textView.textStorage.string as NSString
                guard NSMaxRange(range) <= text.length else { return }
                // Drop leading/trailing whitespace from both the quote and its range.
                let selected = text.substring(with: range) as NSString
                let content = selected.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted)
                guard content.location != NSNotFound else { return }
                let last = selected.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted, options: .backwards)
                let trimmed = NSRange(location: range.location + content.location,
                                      length: NSMaxRange(last) - content.location)
                self.parent.onAddNote(trimmed, text.substring(with: trimmed))
                textView.selectedTextRange = nil
            }
            return UIMenu(children: Self.menuElements(suggestedActions, inserting: addNote))
        }

        private static let menuLog = Logger(subsystem: "com.koro.reader", category: "editMenu")

        /// Arranges the selection menu so Translate and "Add to Notes" both stay among
        /// the first visible quick actions. Inside the system lookup group the order
        /// becomes Translate, Add to Notes, Look Up, …; whatever groups the system puts
        /// before it (Copy, possibly Select All / Share) are left untouched.
        /// Fallbacks keep "Add to Notes" near the front rather than in the overflow:
        /// - no Translate in the lookup group → first item of the lookup group;
        /// - no lookup group → right after the standard edit group (Copy), else first.
        private static func menuElements(_ suggested: [UIMenuElement], inserting addNote: UIAction) -> [UIMenuElement] {
            var elements = suggested
            guard let lookupIndex = elements.firstIndex(where: { ($0 as? UIMenu)?.identifier == .lookup }),
                  let lookup = elements[lookupIndex] as? UIMenu else {
                menuLog.debug("Edit menu has no lookup group; placing Add to Notes after standard edit actions")
                let editIndex = elements.firstIndex(where: { ($0 as? UIMenu)?.identifier == .standardEdit })
                elements.insert(addNote, at: editIndex.map { $0 + 1 } ?? 0)
                return elements
            }

            var lookupChildren = lookup.children
            if let translateIndex = lookupChildren.firstIndex(where: { Self.isTranslate($0) }) {
                let translate = lookupChildren.remove(at: translateIndex)
                lookupChildren.insert(contentsOf: [translate, addNote], at: 0)
            } else {
                menuLog.debug("Translate not found in lookup group; placing Add to Notes first in it")
                lookupChildren.insert(addNote, at: 0)
            }
            elements[lookupIndex] = lookup.replacingChildren(lookupChildren)
            return elements
        }

        /// System Translate item. Its title is localized, so match on the command's
        /// selector (currently `_translate:`) or, if it's a UIAction, its identifier.
        private static func isTranslate(_ element: UIMenuElement) -> Bool {
            if let command = element as? UICommand {
                return NSStringFromSelector(command.action).lowercased().contains("translate")
            }
            if let action = element as? UIAction {
                return action.identifier.rawValue.lowercased().contains("translate")
            }
            return false
        }

        // Let the touch observer run alongside every other gesture (selection,
        // scrolling, tap-to-seek) so it never blocks them. Scoped to the observer only.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            gestureRecognizer is TouchObserverGestureRecognizer
                || otherGestureRecognizer is TouchObserverGestureRecognizer
        }

        // Detect manual scrolling
        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            lastUserInteraction = Date()
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            lastUserInteraction = Date()
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            lastUserInteraction = Date()
        }
    }
}

/// Observes whether any finger is on the view. Never recognizes, never delays or
/// cancels touches, so UITextView's own selection/scroll gestures are unaffected.
final class TouchObserverGestureRecognizer: UIGestureRecognizer {
    private let onChange: (Bool) -> Void
    private var activeTouches = 0

    init(onChange: @escaping (Bool) -> Void) {
        self.onChange = onChange
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    // Never let another recognizer (e.g. UITextView's selection/loupe gestures) force
    // us to fail mid-drag — we'd stop receiving touches and miss the finger lifting.
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        if activeTouches == 0 { onChange(true) }
        activeTouches += touches.count
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        touchesFinished(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        touchesFinished(touches)
    }

    private func touchesFinished(_ touches: Set<UITouch>) {
        activeTouches = max(0, activeTouches - touches.count)
        if activeTouches == 0 {
            onChange(false)
            state = .failed // end this sequence so UIKit resets us
        }
    }

    override func reset() {
        super.reset()
        if activeTouches > 0 {
            activeTouches = 0
            onChange(false)
        }
    }
}

extension UITextView {
    func nsRange(from range: UITextRange) -> NSRange? {
        let location = self.offset(from: self.beginningOfDocument, to: range.start)
        let length = self.offset(from: range.start, to: range.end)
        return NSRange(location: location, length: length)
    }
}
