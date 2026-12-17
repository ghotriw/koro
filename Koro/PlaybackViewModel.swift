import AVFoundation
import Combine
import NowPlaying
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
        private var interruptionObservers: [NotificationCenter.ObservationToken] = []
        private var resumeAfterInterruption = false
    #endif
    /// What this reader publishes to the system's Now Playing surfaces.
    private let nowPlaying = ReaderNowPlaying()
    /// Publishes `nowPlaying` while this reader has audio; `nil` removes it from the system.
    private var mediaSession: MediaSession<ReaderNowPlaying>?
    /// The last published elapsed time, its timestamp and rate, to spot drift from the real player.
    private var publishedPlayback: (elapsed: TimeInterval, date: Date, rate: Double)?
    private struct PublishedContent: Equatable {
        var title: String
        var authorName: String
        var duration: TimeInterval?
        /// The folder's cover image, if it has one; otherwise the artwork is drawn from the title.
        var coverImageName: String?
    }
    private var publishedContent: PublishedContent?
    /// The reader whose session was last made the app's primary one (the one on the Lock Screen).
    private static weak var nowPlayingOwner: PlaybackViewModel?
    /// The latest claim on Now Playing; each new claim waits for it, then runs.
    private static var lastClaim: Task<Void, Never>?
    /// Bumped by every claim, so a claim superseded while queued is skipped.
    private static var claimGeneration = 0
    /// Every live view model, so Now Playing can be handed to one still playing when the owner goes away.
    private static let liveModels = NSHashTable<PlaybackViewModel>.weakObjects()
    private var endObserver: NSObjectProtocol?
    /// File the current `player` was built from, to tell a re-appearance from new audio.
    private var loadedAudioURL: URL?
    /// Tokens the current `player` was built with; same file name + same tokens = same audio.
    private var loadedTokens: Data?

    init(entry: Entry) {
        self.entry = entry
        nowPlaying.owner = self
        loadTokens()
        Self.liveModels.add(self)
        #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            interruptionObservers = [
                NotificationCenter.default.addObserver(of: session, for: .didBecomeInactive) { [weak self] message in
                    // Our own deactivations (pause, release) aren't interruptions.
                    guard case .systemInterruption = message.deactivationResult else { return }
                    self?.handleInterruptionBegan()
                },
                NotificationCenter.default.addObserver(of: session, for: .resumptionRecommendation) {
                    [weak self] message in
                    self?.handleResumptionRecommendation(message.recommendation)
                },
            ]
        #endif
    }

    isolated deinit {
        player?.pause()
        if let observer = timeObserver {
            player?.removeTimeObserver(observer)
        }
        #if os(iOS)
            let token = audioSessionToken
            for observer in interruptionObservers {
                NotificationCenter.default.removeObserver(observer)
            }
        #endif
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        Task { @MainActor in
            #if os(iOS)
                AudioSessionController.shared.release(token)
            #endif
            PlaybackViewModel.reassignNowPlaying()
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
            resignNowPlaying()
            return
        }

        let playerItem = AVPlayerItem(url: currentURL)
        let player = AVPlayer(playerItem: playerItem)
        self.player = player
        durationSubscription = playerItem.publisher(for: \.duration)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] time in
                self?.duration = time.seconds.isFinite ? time.seconds : nil
                self?.updateNowPlaying()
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
                self.correctNowPlayingDrift()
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
                self?.updateNowPlaying()
            }
        }

        if mediaSession == nil {
            mediaSession = MediaSession(nowPlaying)
        }
        updateNowPlaying()
        // Takes the lock-screen/headphone controls only if no other reader is playing.
        claimNowPlaying()
    }

    /// The entry's audio changed underneath us: regenerated (same file name, new tokens), replaced by
    /// sync, or removed by a text edit. Rebuild the player, or tear everything down if there's no audio.
    /// New audio starts from the beginning: positions in the old audio don't map onto it.
    func audioDidChange() {
        if entry.audioFileURL == nil {
            teardownPlayer()
            wordTokens = []
            resignNowPlaying()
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
            updateNowPlaying()
        }
    }

    func play() {
        if !isPlaying { togglePlayback() }
    }

    func pause() {
        if isPlaying { togglePlayback() }
    }

    func togglePlayback() {
        // No audio yet, or its file is missing.
        guard player != nil else { return }
        if isPlaying {
            player?.pause()
        } else {
            #if os(iOS)
                let activation = AudioSessionController.shared.acquire(audioSessionToken)
            #endif
            claimNowPlaying(startingPlayback: true)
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
        updateNowPlaying()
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
                updateNowPlaying()
            } else if player.rate == 0 {
                player.play()
                player.rate = playbackRate
                updateNowPlaying()
            }
        }

        /// Calls and Siri pause the player and deactivate the session; keep `isPlaying` truthful so the
        /// next Play tap re-acquires the session, and resume when the system says it's appropriate.
        private func handleInterruptionBegan() {
            resumeAfterInterruption = isPlaying
            if isPlaying {
                isPlaying = false
                updateNowPlaying()
            }
        }

        private func handleResumptionRecommendation(_ recommendation: AVAudioSession.ResumptionRecommendation) {
            if resumeAfterInterruption && recommendation == .shouldResume && !isPlaying {
                togglePlayback()
            }
            resumeAfterInterruption = false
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
        seek(toTime: currentTime + seconds)
    }

    /// Seeks to `time`, clamped to the audio, and highlights the word there.
    func seek(toTime time: TimeInterval) {
        guard let player else { return }
        let newTime = max(0, min(time, duration ?? .infinity))
        seekPlayer(player, to: newTime)
        updateHighlight(at: newTime)
        updateNowPlaying()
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
        } else {
            updateNowPlaying()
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

    // MARK: - Now Playing

    /// Makes this reader's session the app's primary one, so the Lock Screen, Control Center and
    /// headphone buttons show and drive it. Called when it starts playing (so the reader that's
    /// actually playing always owns them), when its player is set up and no other reader is playing,
    /// and by `reassignNowPlaying` when the owner goes away.
    /// - Parameter startingPlayback: the person just pressed Play; on iOS, also take the Lock Screen
    ///   from other apps (the system ignores this while the app is in the background).
    private func claimNowPlaying(startingPlayback: Bool = false) {
        guard let mediaSession else { return }
        // A reader that isn't starting playback (just opened, or handed the controls) must not take
        // them from another window's audio. Checked against `isPlaying`, which flips the moment Play
        // is pressed, not `nowPlayingOwner`, which is set only once that reader's claim completes:
        // otherwise this claim could supersede the playing reader's pending one.
        if !startingPlayback, Self.liveModels.allObjects.contains(where: { $0 !== self && $0.isPlaying }) {
            return
        }
        Self.claimGeneration += 1
        let generation = Self.claimGeneration
        let previous = Self.lastClaim
        // Claims run one after another, so the latest one always finishes last and wins.
        Self.lastClaim = Task { [weak self] in
            await previous?.value
            // Superseded by a later claim, or this reader withdrew the session in the meantime.
            guard let self, generation == Self.claimGeneration, self.mediaSession === mediaSession else { return }
            var claimed = false
            // Always become the app's primary session: the system-primary request below does nothing
            // in the background (e.g. resuming after an interruption), so it can't be relied on for it.
            do {
                try await mediaSession.requestToBecomeApplicationPrimary()
                claimed = true
            } catch {
                print("❌ Now Playing: couldn't become application primary: \(error)")
            }
            #if os(iOS)
                if startingPlayback {
                    do {
                        try await mediaSession.requestToBecomeSystemPrimary()
                        claimed = true
                    } catch {
                        print("❌ Now Playing: couldn't become system primary: \(error)")
                    }
                }
            #endif
            // Only a session that really became primary owns the controls; a withdrawn one (resigned
            // while awaiting) has already handed them on, with that claim queued behind this one.
            if claimed, self.mediaSession === mediaSession {
                Self.nowPlayingOwner = self
            }
        }
    }

    #if os(iOS)
        /// Back in the foreground: if this reader plays but lost the Lock Screen while in the
        /// background (where the system-primary request has no effect), take it back.
        func sceneDidBecomeActive() {
            guard Self.nowPlayingOwner === self, isPlaying, let mediaSession, !mediaSession.isSystemPrimary else {
                return
            }
            claimNowPlaying(startingPlayback: true)
        }
    #endif

    /// After the owner went away: hand Now Playing to a reader that's still playing, or to any reader
    /// with audio. With none left there's no session, and the system clears the Lock Screen.
    private static func reassignNowPlaying() {
        guard nowPlayingOwner == nil else { return }
        let candidates = liveModels.allObjects.filter { $0.mediaSession != nil }
        (candidates.first(where: { $0.isPlaying }) ?? candidates.first)?.claimNowPlaying()
    }

    /// Withdraws this reader's session (it no longer has audio) and hands Now Playing on.
    private func resignNowPlaying() {
        mediaSession = nil
        publishedPlayback = nil
        publishedContent = nil
        nowPlaying.content = nil
        nowPlaying.playbackSnapshot = nil
        guard Self.nowPlayingOwner === self else { return }
        Self.nowPlayingOwner = nil
        Self.reassignNowPlaying()
    }

    /// Publishes the entry's metadata and the current playback position, state and rate. The system
    /// extrapolates the position from the snapshot, so this runs at playback events, not every tick.
    private func updateNowPlaying() {
        guard mediaSession != nil else { return }
        updateNowPlayingContent()
        updateNowPlayingSnapshot()
    }

    private func updateNowPlayingContent() {
        let content = PublishedContent(
            title: entry.title,
            authorName: entry.folder?.name ?? "Koro",
            duration: duration,
            coverImageName: entry.folder?.coverImageName
        )
        // Reassigning unchanged content would make the session resend it.
        if content != publishedContent || nowPlaying.content == nil {
            publishedContent = content
            nowPlaying.content = BookContent(
                id: entry.id.uuidString,
                title: content.title,
                authorName: content.authorName,
                duration: content.duration.map(MediaDuration.finite),
                artwork: Self.artwork(title: content.title, coverImageName: content.coverImageName)
            )
        }
    }

    /// The cover the library shows: the folder's image, or the title's gradient and initial. Takes
    /// plain values rather than `entry`, since the system may ask for it after the entry is gone.
    private static func artwork(title: String, coverImageName: String?) -> Artwork {
        // A new id makes the system ask again, so it must change whenever the picture does.
        Artwork(id: "\(coverImageName ?? "generated")|\(title)") { size in
            let image = await MainActor.run {
                let side = max(size.width, size.height, 1)
                let renderer = ImageRenderer(
                    content: CoverArtwork(
                        title: title, imageName: coverImageName, size: side, isFolder: false, iconName: nil
                    )
                )
                // Render the requested size as is; if it turns out to be in points, raise this to the display scale.
                renderer.scale = 1
                return renderer.cgImage
            }
            guard let image else { throw ArtworkRepresentation.ArtworkRepresentationError.noRepresentationAvailable }
            return try ArtworkRepresentation(cgImage: image)
        }
    }

    /// Publishes the playback position, state and rate. Reads no `entry` property, so the per-tick
    /// drift check can't touch a model that sync has just deleted.
    private func updateNowPlayingSnapshot() {
        let rate = isPlaying ? Double(playbackRate) : 0
        let now = Date.now
        publishedPlayback = (currentTime, now, rate)
        nowPlaying.playbackSnapshot = MediaPlaybackSnapshot(
            state: isPlaying ? .playing(rate: playbackRate) : .paused,
            elapsedTime: currentTime,
            timestamp: now
        )
    }

    /// Republishes the position if the player strayed from where the system extrapolates it
    /// (a stall, or a seek that landed elsewhere).
    private func correctNowPlayingDrift() {
        guard let published = publishedPlayback, seekTarget == nil else { return }
        let expected = published.elapsed + Date.now.timeIntervalSince(published.date) * published.rate
        if abs(expected - currentTime) > 0.5 {
            updateNowPlayingSnapshot()
        }
    }
}
