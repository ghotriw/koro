import AVFoundation
import Combine
import NowPlaying
import Observation
import SwiftData
import SwiftUI

/// The app's one player. It holds the entry being listened to, whichever reader shows it, and publishes
/// it to the system's Now Playing surfaces.
///
/// For now playback still ends with the last reader of the entry: readers register with `readerOpened` and
/// `readerClosed`.
@Observable
final class PlaybackSession {
    enum Failure: Equatable {
        /// The entry has no audio file, or it is gone from disk.
        case missing
        /// A text edit or sync removed the audio.
        case removed
        case unplayable
    }

    enum State: Equatable {
        case idle
        case preparing
        /// Loaded; plays when `playWhenReady` is set.
        case ready
        case failed(Failure)
    }

    private(set) var state = State.idle
    private(set) var entryID: UUID?
    /// Whether the user wants audio to play, apart from the audio being ready.
    private(set) var playWhenReady = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval?
    /// Loaded or finished and not moved since: no word is being spoken yet.
    private(set) var isAtStart = true

    /// The user has played the loaded entry, so only another Play moves the session away from it.
    @ObservationIgnored private var hasPlayed = false

    /// Places chosen in readers without the player, such as a note: the next load of the entry starts there.
    private var cues: [UUID: TimeInterval] = [:]

    var rate: Float = 1 {
        didSet {
            guard rate != oldValue else { return }
            if playWhenReady { player?.rate = rate }
            updateNowPlaying()
        }
    }

    private let context: ModelContext
    private let publishesNowPlaying: Bool
    @ObservationIgnored private var player: AVPlayer?
    /// The loaded item, to tell one load from the next.
    var currentItem: AVPlayerItem? { player?.currentItem }
    /// Bumped by every load and unload; work started for an earlier one is ignored.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var itemSubscriptions: Set<AnyCancellable> = []
    @ObservationIgnored private var saveObserver: NSObjectProtocol?
    @ObservationIgnored private var audioObserver: NotificationCenter.ObservationToken?
    @ObservationIgnored private var replacementObserver: NotificationCenter.ObservationToken?
    /// Target of the latest explicit seek. Until the player reports a time near it, the periodic
    /// observer must not overwrite it with the pre-seek time. Tracked through the observer rather than
    /// a seek completion handler: one on an item that isn't `.readyToPlay` yet raises an exception.
    @ObservationIgnored private var seekTarget: TimeInterval?
    @ObservationIgnored private var seekDeadline = Date.distantPast
    /// The position last read from or written to the entry. Saving an unchanged one would date it now and
    /// overwrite a newer position from another device.
    @ObservationIgnored private var savedTime: TimeInterval = 0
    /// Entry ids of the open readers, the most recent last.
    @ObservationIgnored private var readers: [UUID] = []

    #if os(iOS)
        /// Identifies this player to `AudioSessionController`.
        @ObservationIgnored private let audioSessionToken = UUID()
        @ObservationIgnored private var sessionObservers: [NotificationCenter.ObservationToken] = []
        @ObservationIgnored private var routeObserver: NSObjectProtocol?
        @ObservationIgnored private var resumeAfterInterruption = false
    #endif

    @ObservationIgnored private let nowPlaying = ReaderNowPlaying()
    /// Publishes `nowPlaying` from the first Play until the session is emptied.
    @ObservationIgnored private var mediaSession: MediaSession<ReaderNowPlaying>?
    /// The last published elapsed time, its timestamp and rate, to spot drift from the real player.
    @ObservationIgnored private var publishedPlayback: (elapsed: TimeInterval, date: Date, rate: Double)?
    private struct PublishedContent: Equatable {
        var id: UUID
        var title: String
        var authorName: String
        var duration: TimeInterval?
        /// The folder's cover image, if it has one; otherwise the artwork is drawn from the title.
        var coverImageName: String?
    }
    @ObservationIgnored private var publishedContent: PublishedContent?

    init(context: ModelContext, publishesNowPlaying: Bool = true) {
        self.context = context
        self.publishesNowPlaying = publishesNowPlaying
        nowPlaying.owner = self
        saveObserver = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave, object: context, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dropDeletedEntry() }
        }
        audioObserver = NotificationCenter.default.addObserver(for: AudioLibrary.Change.self) { [weak self] change in
            self?.audioDidChange(change)
        }
        replacementObserver = NotificationCenter.default.addObserver(for: AudioLibrary.WillChange.self) {
            [weak self] change in
            guard change.entryID == self?.entryID else { return }
            self?.savePosition()
        }
        #if os(iOS)
            observeAudioSession()
        #endif
    }

    isolated deinit {
        unload()
        if let saveObserver { NotificationCenter.default.removeObserver(saveObserver) }
        if let audioObserver { NotificationCenter.default.removeObserver(audioObserver) }
        if let replacementObserver { NotificationCenter.default.removeObserver(replacementObserver) }
        #if os(iOS)
            for observer in sessionObservers { NotificationCenter.default.removeObserver(observer) }
            if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        #endif
    }

    // MARK: - Readers

    func readerOpened(_ id: UUID) {
        readers.append(id)
    }

    /// Loads the entry, paused, unless the session already has it or holds one the user has listened to,
    /// playing or paused: the system controls stay with that one.
    /// - Parameter restorePosition: start at the entry's saved position; false when the caller positions
    ///   playback itself.
    func prepare(_ id: UUID, restorePosition: Bool = true) {
        guard !playWhenReady, player == nil || (entryID != id && !hasPlayed) else { return }
        load(id, at: restorePosition ? nil : 0)
    }

    func readerClosed(_ id: UUID) {
        guard let index = readers.lastIndex(of: id) else { return }
        readers.remove(at: index)
        if !readers.contains(id) { cues[id] = nil }
        guard entryID == id, !readers.contains(id) else { return }
        savePosition()
        stop()
        // Another window's reader takes the player over, paused.
        if let next = readers.last { prepare(next) }
    }

    func cue(_ id: UUID, at time: TimeInterval) {
        cues[id] = time
        // There is no player to tell where the audio ends, so ask the file.
        guard let url = audioFile(of: id) else { return }
        let revision = AudioLibrary.revision(of: id)
        Task {
            guard let duration = try? await AVURLAsset(url: url).load(.duration).seconds, duration.isFinite,
                AudioLibrary.revision(of: id) == revision, let cue = cues[id], cue > duration
            else { return }
            cues[id] = duration
        }
    }

    func cuedTime(for id: UUID) -> TimeInterval? { cues[id] }

    // MARK: - Controls

    /// Moves the session to the entry and plays it, from `time` or its saved position.
    func play(_ id: UUID, at time: TimeInterval? = nil) {
        if entryID != id || player == nil {
            load(id, at: time)
        } else if let time {
            seek(to: time)
        }
        play()
    }

    func play() {
        if player == nil, let entryID { load(entryID) }
        guard let player, !playWhenReady else { return }
        playWhenReady = true
        hasPlayed = true
        isAtStart = false
        #if os(iOS)
            let activation = AudioSessionController.shared.acquire(audioSessionToken)
        #endif
        claimNowPlaying()
        player.play()
        player.rate = rate
        #if os(iOS)
            let started = generation
            Task { [weak self] in
                let activated = await activation.value
                self?.reconcileAfterActivation(activated: activated, generation: started)
            }
        #endif
        updateNowPlaying()
    }

    func pause() {
        #if os(iOS)
            resumeAfterInterruption = false
        #endif
        guard playWhenReady else { return }
        player?.pause()
        playWhenReady = false
        updateNowPlaying()
    }

    func togglePlayback() {
        if playWhenReady { pause() } else { play() }
    }

    func skip(by seconds: TimeInterval) {
        seek(to: currentTime + seconds)
    }

    /// Seeks to `time`, clamped to the audio.
    func seek(to time: TimeInterval) {
        guard let player else { return }
        seek(player, to: max(0, min(time, duration ?? .infinity)))
        isAtStart = false
        updateNowPlaying()
    }

    /// Writes the position to the loaded entry, if it moved since it was last read or written.
    func savePosition() {
        // The player lands within a fraction of a second of where it was sent: that is not a move.
        guard player != nil, abs(currentTime - savedTime) > 0.1, let entry else { return }
        entry.recordPosition(seconds: currentTime, duration: duration)
        savedTime = currentTime
    }

    // MARK: - Loading

    private var entry: Entry? {
        entryID.flatMap(entry(with:))
    }

    private func entry(with id: UUID) -> Entry? {
        let descriptor = FetchDescriptor<Entry>(predicate: #Predicate { $0.id == id })
        return (try? context.fetch(descriptor))?.first { !$0.isDeleted }
    }

    private func audioFile(of id: UUID) -> URL? {
        entry(with: id)?.audioFileURL.map(AudioLibrary.file(of:))
    }

    /// Builds a player for the entry's audio, keeping `playWhenReady` if it is the same entry.
    /// - Parameter time: where to start; when nil, the entry's cue or else its saved position.
    private func load(_ id: UUID, at time: TimeInterval? = nil) {
        if entryID != id {
            savePosition()
            pause()
            hasPlayed = false
        }
        teardownPlayer()
        entryID = id
        let cue = cues.removeValue(forKey: id)
        guard let entry, let url = entry.audioFileURL.map(AudioLibrary.file(of:)),
            FileManager.default.fileExists(atPath: url.path)
        else {
            fail(.missing)
            return
        }
        state = .preparing
        let current = generation
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        self.player = player

        item.publisher(for: \.duration)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] time in
                guard let self, current == self.generation else { return }
                self.duration = time.seconds.isFinite ? time.seconds : nil
                // The starting place was chosen before the end of the audio was known.
                if let duration = self.duration, let player = self.player, self.currentTime > duration {
                    self.seek(player, to: duration)
                }
                self.updateNowPlaying()
            }
            .store(in: &itemSubscriptions)
        item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self, current == self.generation else { return }
                switch status {
                case .readyToPlay: self.state = .ready
                case .failed:
                    self.teardownPlayer()
                    self.fail(.unplayable)
                default: break
                }
            }
            .store(in: &itemSubscriptions)

        let chosen = time ?? cue
        let saved = entry.startTime()
        let start = max(0, chosen ?? saved ?? 0)
        savedTime = chosen == nil ? start : saved ?? 0
        if start > 0 || cue != nil {
            seek(player, to: start)
            isAtStart = false
        }

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.05, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, current == self.generation else { return }
                if let target = self.seekTarget {
                    // Ignore stale pre-seek times; give up waiting after the deadline.
                    guard abs(time.seconds - target) < 0.25 || Date() > self.seekDeadline else { return }
                    self.seekTarget = nil
                }
                self.currentTime = time.seconds
                self.correctNowPlayingDrift()
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, current == self.generation else { return }
                self.didPlayToEnd()
            }
        }

        if playWhenReady {
            isAtStart = false
            player.play()
            player.rate = rate
        }
        updateNowPlaying()
    }

    private func seek(_ player: AVPlayer, to time: TimeInterval) {
        // Each seek supersedes the previous target, even before the first observer callback.
        seekTarget = time
        seekDeadline = Date().addingTimeInterval(2)
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = time
    }

    private func didPlayToEnd() {
        playWhenReady = false
        seekTarget = nil
        player?.seek(to: .zero)
        currentTime = 0
        isAtStart = true
        updateNowPlaying()
    }

    private func teardownPlayer() {
        generation += 1
        player?.pause()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        itemSubscriptions = []
        player = nil
        duration = nil
        currentTime = 0
        isAtStart = true
        seekTarget = nil
    }

    private func fail(_ failure: Failure) {
        state = .failed(failure)
        playWhenReady = false
        releaseAudioSession()
        resignNowPlaying()
    }

    /// Releases everything without saving the position.
    private func unload() {
        teardownPlayer()
        playWhenReady = false
        releaseAudioSession()
        resignNowPlaying()
    }

    private func stop() {
        unload()
        entryID = nil
        hasPlayed = false
        state = .idle
    }

    private func releaseAudioSession() {
        #if os(iOS)
            resumeAfterInterruption = false
            AudioSessionController.shared.release(audioSessionToken)
        #endif
    }

    // MARK: - Changes to the entry

    private func dropDeletedEntry() {
        guard entryID != nil, entry == nil else { return }
        stop()
    }

    private func audioDidChange(_ change: AudioLibrary.Change) {
        // A place in the previous audio.
        cues[change.entryID] = nil
        guard change.entryID == entryID else {
            // An open reader whose entry just got audio, such as one generating it.
            if change.kind == .installed, readers.contains(change.entryID) { prepare(change.entryID) }
            return
        }
        switch change.kind {
        case .installed:
            // The installer left the position that suits the new audio.
            load(change.entryID)
        case .removed:
            teardownPlayer()
            fail(.removed)
        }
    }

    // MARK: - Audio session

    #if os(iOS)
        private func observeAudioSession() {
            let session = AVAudioSession.sharedInstance()
            sessionObservers = [
                NotificationCenter.default.addObserver(of: session, for: .didBecomeInactive) { [weak self] message in
                    // Our own deactivations (pause, release) aren't interruptions.
                    guard case .systemInterruption = message.deactivationResult else { return }
                    self?.interruptionBegan()
                },
                NotificationCenter.default.addObserver(of: session, for: .resumptionRecommendation) {
                    [weak self] message in
                    self?.resume(on: message.recommendation)
                },
            ]
            routeObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
            ) { [weak self] notification in
                let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
                // Headphones were unplugged: the player stops by itself, and must not come back.
                MainActor.assumeIsolated { self?.pause() }
            }
        }

        /// Playback starts before session activation finishes (to keep the tap instant). Once it has:
        /// on failure, show the player as paused; on success, restart the player if a deactivation
        /// that was already in flight stopped it in the meantime.
        private func reconcileAfterActivation(activated: Bool, generation started: Int) {
            guard started == generation, playWhenReady, let player else { return }
            if !activated {
                pause()
            } else if player.rate == 0 {
                player.play()
                player.rate = rate
                updateNowPlaying()
            }
        }

        /// Calls and Siri pause the player and deactivate the session; keep the state truthful so the
        /// next Play tap re-acquires the session.
        private func interruptionBegan() {
            let wasPlaying = playWhenReady
            pause()
            resumeAfterInterruption = wasPlaying
        }

        private func resume(on recommendation: AVAudioSession.ResumptionRecommendation) {
            if resumeAfterInterruption && recommendation == .shouldResume { play() }
            resumeAfterInterruption = false
        }
    #endif

    // MARK: - Now Playing

    /// Makes the session the app's primary one, so the Lock Screen, Control Center and headphone buttons
    /// show and drive it. On iOS, also takes the Lock Screen from other apps (the system ignores that while
    /// the app is in the background).
    private func claimNowPlaying() {
        guard publishesNowPlaying else { return }
        let mediaSession = self.mediaSession ?? MediaSession(nowPlaying)
        self.mediaSession = mediaSession
        Task { [weak self] in
            // Withdrawn in the meantime.
            guard self?.mediaSession === mediaSession else { return }
            // Always become the app's primary session: the system-primary request below does nothing
            // in the background (e.g. resuming after an interruption), so it can't be relied on for it.
            do {
                try await mediaSession.requestToBecomeApplicationPrimary()
            } catch {
                print("❌ Now Playing: couldn't become application primary: \(error)")
            }
            #if os(iOS)
                do {
                    try await mediaSession.requestToBecomeSystemPrimary()
                } catch {
                    print("❌ Now Playing: couldn't become system primary: \(error)")
                }
            #endif
        }
    }

    #if os(iOS)
        /// Back in the foreground: if playback lost the Lock Screen while in the background (where the
        /// system-primary request has no effect), take it back.
        func sceneDidBecomeActive() {
            guard playWhenReady, let mediaSession, !mediaSession.isSystemPrimary else { return }
            claimNowPlaying()
        }
    #endif

    private func resignNowPlaying() {
        mediaSession = nil
        publishedPlayback = nil
        publishedContent = nil
        nowPlaying.content = nil
        nowPlaying.playbackSnapshot = nil
    }

    /// Publishes the entry's metadata and the current playback position, state and rate. The system
    /// extrapolates the position from the snapshot, so this runs at playback events, not every tick.
    private func updateNowPlaying() {
        guard mediaSession != nil else { return }
        updateNowPlayingContent()
        updateNowPlayingSnapshot()
    }

    private func updateNowPlayingContent() {
        guard let entry else { return }
        let content = PublishedContent(
            id: entry.id,
            title: entry.title,
            authorName: entry.folder?.name ?? "Koro",
            duration: duration,
            coverImageName: entry.folder?.coverImageName
        )
        // Reassigning unchanged content would make the session resend it.
        if content != publishedContent || nowPlaying.content == nil {
            publishedContent = content
            nowPlaying.content = BookContent(
                id: content.id.uuidString,
                title: content.title,
                authorName: content.authorName,
                duration: content.duration.map(MediaDuration.finite),
                artwork: Self.artwork(title: content.title, coverImageName: content.coverImageName)
            )
        }
    }

    /// The cover the library shows: the folder's image, or the title's gradient and initial. Takes
    /// plain values rather than the entry, since the system may ask for it after the entry is gone.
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
        let now = Date.now
        publishedPlayback = (currentTime, now, playWhenReady ? Double(rate) : 0)
        nowPlaying.playbackSnapshot = MediaPlaybackSnapshot(
            state: playWhenReady ? .playing(rate: rate) : .paused,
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
