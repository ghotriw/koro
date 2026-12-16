import AVFoundation
import Combine
import MediaPlayer
import SwiftUI

class PlaybackViewModel: ObservableObject {
    @Published var player: AVPlayer?
    @Published var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval?
    private var durationSubscription: AnyCancellable?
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
    #if os(iOS)
        /// Identifies this player to `AudioSessionController` (unique, unlike `ObjectIdentifier`).
        private let audioSessionToken = UUID()
        private var interruptionObserver: NSObjectProtocol?
        private var resumeAfterInterruption = false
    #endif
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
        #if os(iOS)
            interruptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                queue: .main
            ) { [weak self] note in
                guard let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
                let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                MainActor.assumeIsolated { self?.handleInterruption(rawType: rawType, rawOptions: rawOptions) }
            }
        #endif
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
        #if os(iOS)
            let token = audioSessionToken
            if let interruptionObserver {
                NotificationCenter.default.removeObserver(interruptionObserver)
            }
        #endif
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        Task { @MainActor in
            #if os(iOS)
                AudioSessionController.shared.release(token)
            #endif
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
        durationSubscription = playerItem.publisher(for: \.duration)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] time in
                self?.duration = time.seconds.isFinite ? time.seconds : nil
            }
        loadedAudioURL = currentURL
        loadedTokens = entry.tokens

        if restorePosition, let lastPos = entry.lastPosition, lastPos > 0 {
            seekPlayer(player, to: lastPos)
            updateHighlight(at: lastPos)
        }

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.05, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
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

        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: playerItem, queue: .main
        ) { [weak self] _ in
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
        durationSubscription = nil
        duration = nil
        loadedAudioURL = nil
        loadedTokens = nil
        if isPlaying {
            isPlaying = false
        }
        currentTime = 0
        activeRange = nil
        seekTarget = nil
        #if os(iOS)
            resumeAfterInterruption = false
            AudioSessionController.shared.release(audioSessionToken)
        #endif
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
            #if os(iOS)
                let activation = AudioSessionController.shared.acquire(audioSessionToken)
            #endif
            claimRemoteCommands()
            player?.play()
            player?.rate = playbackRate
            #if os(iOS)
                Task { [weak self] in
                    let activated = await activation.value
                    self?.reconcileAfterActivation(activated: activated)
                }
            #endif
        }
        isPlaying.toggle()
        updateNowPlayingInfo()
    }

    #if os(iOS)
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

    #endif
    private func seekPlayer(_ player: AVPlayer, to time: TimeInterval) {
        // Each seek supersedes the previous target, even before the first observer callback.
        seekTarget = time
        seekDeadline = Date().addingTimeInterval(2)
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = time
    }

    func skip(by seconds: TimeInterval) {
        guard let player else { return }
        let newTime = max(0, min(currentTime + seconds, duration ?? .infinity))
        seekPlayer(player, to: newTime)
        updateHighlight(at: newTime)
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
        guard let token = wordTokens.first(where: { NSIntersectionRange($0.nsRange, nsRange).length > 0 }) else {
            return
        }
        guard let player else { return }
        seekPlayer(player, to: token.startTime)
        activeRange = token.nsRange
        if autoplay && !isPlaying {
            togglePlayback()
        }
    }

    private func updateHighlight(at time: TimeInterval) {
        var token = wordTokens.first { $0.startTime <= time && time < $0.endTime }
        // A saved pause can fall in silence between words.
        if token == nil, !isPlaying, time > 0 {
            token = wordTokens.last { $0.startTime <= time }
        }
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
        for command in [
            commandCenter.playCommand, commandCenter.pauseCommand,
            commandCenter.skipForwardCommand, commandCenter.skipBackwardCommand,
        ] {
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
            var nowPlayingInfo = MPNowPlayingInfoCenter.default().nowPlayingInfo
        else { return }

        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? Double(playbackRate) : 0.0

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
    }
}
