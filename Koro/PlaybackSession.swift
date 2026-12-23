import AVFoundation
import BookImport
import Combine
import NowPlaying
import Observation
import SwiftData
import SwiftUI

/// The app's one player. It holds the entry being listened to, whichever reader shows it, and publishes
/// it to the system's Now Playing surfaces.
///
/// Playback outlives the readers. They register with `readerOpened` and `readerClosed` only so the session
/// can tell an entry that is merely being previewed from one the user has played.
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
        /// The entry ended and nothing follows: continuous playback is off, or it was the last entry that can
        /// be played.
        case finished
        /// A book's entry to play has no audio yet. The session holds that entry and plays it when audio is
        /// installed for it, if `playWhenReady` still holds.
        case waiting
    }

    private(set) var state = State.idle {
        didSet { if state != oldValue { scheduleQueueSync() } }
    }
    private(set) var entryID: UUID? {
        didSet { if entryID != oldValue { scheduleQueueSync() } }
    }
    /// Whether the user wants audio to play, apart from the audio being ready.
    private(set) var playWhenReady = false {
        didSet { if playWhenReady != oldValue { scheduleQueueSync() } }
    }
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval?
    /// Loaded or finished and not moved since: no word is being spoken yet.
    private(set) var isAtStart = true

    /// The user has played the loaded entry, so only another Play moves the session away from it. Until then
    /// the entry is only a preview for the reader that opened it: it takes no mini-player and goes with its reader.
    private var hasPlayed = false

    /// The session has asked for the audio session and not let it go. Tests read it; the system holds the real one.
    @ObservationIgnored private(set) var audioSessionHeld = false

    /// Whether the mini-player has anything to show: an entry the user played, in any state but idle.
    var hasMiniPlayer: Bool { state != .idle && hasPlayed }

    /// A move of the paused audio that the text follows: a seek, a skip, Previous, Next or a place from another device.
    /// A place read to is not one: the text is there already.
    struct PausedMove: Equatable {
        /// Tells one move from the next, also to the same place.
        var count = 0
        /// Where it led in the text, also where no word is highlighted there: a chapter without audio yet.
        var place: BookPlace?
    }
    private(set) var pausedMove = PausedMove()

    /// Where the user just scrolled to, until the text has been still for `readingDelay`: only then the audio goes
    /// there, so chapters that are scrolled past load nothing.
    private var pendingReading: (place: BookPlace, identity: TextIdentity, settling: Task<Void, Never>)?
    static let readingDelay = Duration.milliseconds(400)
    /// The reading place of the held book as the session last read or wrote it. Another one arrived from elsewhere.
    @ObservationIgnored private var knownBookPlace: BookReadingPlace?

    /// The title of the entry that automatic advance passed over because its audio would not load, until the
    /// user moves the session or the next advance starts.
    private(set) var skippedTitle: String?

    /// Places chosen in readers without the player, such as a note: the next load of the entry starts there.
    private var cues: [UUID: TimeInterval] = [:]

    var rate: Float = 1 {
        didSet {
            guard rate != oldValue else { return }
            if playWhenReady { player?.rate = rate }
            liveSpeech?.player.setRate(rate)
            preparedSpeech?.player.setRate(rate)
            updateNowPlaying()
        }
    }

    private let context: ModelContext
    /// Explicit book jobs and live speech share the queue’s engine slot.
    @ObservationIgnored let queue: AudioQueue
    /// The place in the chapter's text that Play was pressed at while the chapter has no audio. The reading place
    /// takes it, and when the audio arrives the session seeks to its seconds from the new timings.
    @ObservationIgnored private var chosenOffset:
        (entryID: UUID, offset: Int, tappedWord: Bool, identity: TextIdentity?)?
    private(set) var liveSpeech: LiveSpeech?
    @ObservationIgnored var synthesize: LiveSpeech.Synthesize = { text, start, settings, stream in
        try await TTSService.shared.stream(
            text: text, from: start, voiceName: settings.voice, speed: settings.speed, to: stream)
    }
    @ObservationIgnored private var tracksWaitingProgress = false
    @ObservationIgnored private var queueSyncScheduled = false
    private let publishesNowPlaying: Bool
    @ObservationIgnored private var player: AVPlayer?
    /// The loaded item, to tell one load from the next.
    var currentItem: AVPlayerItem? { player?.currentItem }
    /// The load generation: bumped by every load and unload; work started for an earlier one is ignored.
    @ObservationIgnored private(set) var generation = 0
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var itemSubscriptions: Set<AnyCancellable> = []
    @ObservationIgnored private var saveObserver: NSObjectProtocol?
    @ObservationIgnored private var defaultsObserver: NSObjectProtocol?
    @ObservationIgnored private var speechRefreshScheduled = false
    @ObservationIgnored private var audioObserver: NotificationCenter.ObservationToken?
    @ObservationIgnored private var replacementObserver: NotificationCenter.ObservationToken?
    #if os(macOS)
        /// Quitting, including by closing the app's only window, saves the position.
        @ObservationIgnored private var terminationObserver: NSObjectProtocol?
    #endif
    /// Target of the latest explicit seek. Until the player reports a time near it, the periodic
    /// observer must not overwrite it with the pre-seek time. Tracked through the observer rather than
    /// a seek completion handler: one on an item that isn't `.readyToPlay` yet raises an exception.
    @ObservationIgnored private var seekTarget: TimeInterval?
    @ObservationIgnored private var seekDeadline = Date.distantPast
    /// The load began at the entry's saved position, so a position at the end means the beginning.
    @ObservationIgnored private var startedFromSavedPosition = false
    /// Entries that automatic advance has tried in a row and found unplayable.
    @ObservationIgnored private var unplayableWhileAdvancing: Set<UUID>?
    /// The entry whose end started the automatic advance in progress.
    @ObservationIgnored private var advanceOrigin: UUID?
    /// Next or Previous in progress: where it started, so that when nothing playable lies ahead the session goes
    /// back there. Cleared when a load succeeds or the user plays something.
    @ObservationIgnored private var manualMove: ManualMove?
    private struct ManualMove {
        var origin: UUID
        var time: TimeInterval
        var direction: PlaybackDirection
    }
    /// The loaded entry stays `finished` once its audio is ready: the session went back to where it ended.
    @ObservationIgnored private var restingFinished = false
    /// The position last read from or written to the entry. Saving an unchanged one would date it now and
    /// overwrite a newer position from another device.
    @ObservationIgnored private var savedTime: TimeInterval = 0
    /// The dates of the entry's position as the session last read or wrote it. Another date means the position
    /// arrived from elsewhere, by sync or a restore.
    @ObservationIgnored private var knownStamp = PositionStamp()
    /// A save changed the held entry's audio, and `audioDidChange` has not come yet.
    @ObservationIgnored private var postponedSave = false
    /// When the position was last considered for saving while playing.
    @ObservationIgnored private var lastSaveDate = Date()
    /// Decoded word timings and text of the loaded entry, so saving does not decode them every time.
    @ObservationIgnored private let timings = TimingsCache()
    var timingsDecodeCount: Int { timings.decodeCount }
    /// Seconds of playback between saves; at 2× a killed app loses up to twice as much audio.
    static let saveInterval: TimeInterval = 15
    /// Local, never synced: the entry that played last, shown again after a relaunch.
    static let lastEntryKey = "lastPlaybackEntryID"
    @ObservationIgnored private let defaults: UserDefaults
    /// Entry ids of the open readers, the most recent last.
    @ObservationIgnored private(set) var readers: [UUID] = []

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

    init(
        context: ModelContext, publishesNowPlaying: Bool = true, defaults: UserDefaults = .standard,
        queue: AudioQueue? = nil
    ) {
        self.context = context
        // Only the app supplies a queue configured with a persistent library.
        self.queue = queue ?? AudioQueue(work: SpeechWork())
        self.publishesNowPlaying = publishesNowPlaying
        self.defaults = defaults
        nowPlaying.owner = self
        saveObserver = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave, object: context, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.contextDidSave() }
        }
        // The app's voice, which speaks the entries outside books, is kept there.
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.defaultsDidChange() }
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
        #else
            terminationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.settleReading()
                    self?.savePosition()
                }
            }
        #endif
    }

    isolated deinit {
        unload()
        if let saveObserver { NotificationCenter.default.removeObserver(saveObserver) }
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        if let audioObserver { NotificationCenter.default.removeObserver(audioObserver) }
        if let replacementObserver { NotificationCenter.default.removeObserver(replacementObserver) }
        #if os(iOS)
            for observer in sessionObservers { NotificationCenter.default.removeObserver(observer) }
            if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        #else
            if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
        #endif
    }

    // MARK: - Readers

    func readerOpened(_ id: UUID) {
        readers.append(id)
    }

    /// Loads the entry, paused, unless the session already has it or holds one the user has played, playing or
    /// paused: the system controls stay with that one.
    /// - Parameter restorePosition: start at the entry's saved position; false when the caller positions
    ///   playback itself.
    func prepare(_ id: UUID, restorePosition: Bool = true) {
        settleReading()
        guard !playWhenReady else { return }
        if entryID == id {
            // Audio that failed to load gets another try.
            if player == nil && liveSpeech == nil { load(id, at: restorePosition ? nil : 0) }
        } else if !hasPlayed {
            load(id, at: restorePosition ? nil : 0)
        }
    }

    /// An open reader shows this entry again: it is the one to get the player.
    func readerShows(_ id: UUID) {
        guard let index = readers.lastIndex(of: id) else { return }
        readers.append(readers.remove(at: index))
    }

    /// A reader went away. Playback goes on; an entry that was only previewed there is let go.
    func readerClosed(_ id: UUID) {
        settleReading()
        guard let index = readers.lastIndex(of: id) else { return }
        readers.remove(at: index)
        if !readers.contains(id) { cues[id] = nil }
        guard entryID == id, !hasPlayed, !readers.contains(id) else { return }
        stop()
        // A reader still open below it in the navigation stack takes the player over, paused.
        prepareLastReader()
    }

    /// Gives the player to the reader on top, as opening it does: one without audio here is left alone.
    private func prepareLastReader() {
        guard let id = readers.last, let entry = entry(with: id), hasPlayableFile(entry) else { return }
        prepare(id)
    }

    /// Brings back the entry that played last, paused, after a launch.
    func restoreLastEntry() {
        guard entryID == nil, let text = defaults.string(forKey: Self.lastEntryKey), let id = UUID(uuidString: text)
        else { return }
        guard let entry = entry(with: id) else {
            defaults.removeObject(forKey: Self.lastEntryKey)
            return
        }
        // Without a file here the session waits at the entry, unless nothing can speak it.
        guard hasPlayableFile(entry) || waitsWithoutFile(entry) else { return }
        load(id)
        hasPlayed = true
    }

    // MARK: - Reading

    /// The user scrolled to `place`. Once the text has been still for a moment it is the position: the paused audio
    /// goes there, and a text the session does not hold only saves it. While the text plays the audio leads, and
    /// nothing changes.
    func readOn(to place: BookPlace) {
        // Once, for the place dropped and the new one.
        defer { refreshCommandAvailability() }
        dropReading()
        guard let target = entry(with: place.chapter), !plays(target) else { return }
        let settling = Task { [weak self] in
            try? await Task.sleep(for: Self.readingDelay)
            guard !Task.isCancelled else { return }
            self?.settleReading()
        }
        pendingReading = (place, target.textIdentity, settling)
    }

    /// Tells the open readers that the paused audio moved.
    private func notePausedMove() {
        guard !playWhenReady else { return }
        pausedMove = PausedMove(count: pausedMove.count + 1, place: audioTextPlace)
    }

    /// The user scrolls again or chose another place: the last one was only passed.
    func cancelReading() {
        guard pendingReading != nil else { return }
        dropReading()
        refreshCommandAvailability()
    }

    private func dropReading() {
        pendingReading?.settling.cancel()
        pendingReading = nil
    }

    /// Takes the place just scrolled to now, before something that depends on the position.
    func settleReading() {
        guard let reading = pendingReading else { return }
        cancelReading()
        guard let target = entry(with: reading.place.chapter),
            let offset = target.currentOffset(of: reading.place.offset, madeIn: reading.identity)
        else { return }
        take(offset, in: target, named: false)
    }

    /// The user named a place, such as a note or a contents item: it is the position at once, by the rule of `readOn`.
    func choosePlace(_ place: BookPlace) {
        cancelReading()
        guard let target = entry(with: place.chapter) else { return }
        take(place.offset, in: target, named: true)
    }

    /// A chapter was opened at its beginning, and nothing else happened yet: the paused audio goes there, and no place is
    /// written before the user reads or plays. It would be the newest on every device.
    func openStart(of id: UUID) {
        cancelReading()
        guard let target = entry(with: id) else { return }
        take(0, in: target, named: true, saves: false)
    }

    private func take(_ offset: Int, in target: Entry, named: Bool, saves: Bool = true) {
        guard !plays(target) else { return }
        cues[target.id] = nil
        let held = entryID
        let moved = textLeads(target) && moveAudio(to: target, offset: offset, named: named)
        if moved { forgetMoves() }
        if hasPlayed, let entryID, entryID != held { noteListened(entryID) }
        guard saves else {
            // Nor by a later save that finds the audio moved.
            guard moved else { return }
            savedTime = currentTime
            updateNowPlaying()
            return
        }
        if entryID == target.id, liveSpeech != nil || player != nil {
            // One position: the text place is the audio's.
            setBookPlace(chapter: target, offset: audioTextOffset(of: target, at: currentTime))
            // The place read to is also newer than one that arrived meanwhile.
            savePosition(force: moved || target.positionStamp != knownStamp)
        } else {
            let known = target.positionStamp == knownStamp
            // The end of the text would mean that the entry was played through.
            let last = max(0, timings.text(of: target).text.utf16.count - 1)
            target.recordReadingPlace(offset: min(offset, last))
            if entryID == target.id, known { knownStamp = target.positionStamp }
            setBookPlace(chapter: target, offset: offset)
        }
        saveContext("the place read to")
        if moved { updateNowPlaying() }
    }

    /// Whether the session intends to play the text `target` belongs to: the audio leads it.
    private func plays(_ target: Entry) -> Bool { playWhenReady && holdsText(of: target) }

    /// The entry the session holds, or another chapter of its book: a book links its chapters on one screen.
    private func holdsText(of target: Entry) -> Bool {
        guard let entry else { return false }
        if entry.id == target.id { return true }
        guard let folder = entry.folder, folder.kind == .book else { return false }
        return target.isPrimary && target.folder?.id == folder.id
    }

    /// Whether reading `target` moves the audio: in the paused text, and in a text that is only previewed, where it
    /// loads nothing but files. Reading another text leaves the session alone.
    private func textLeads(_ target: Entry) -> Bool {
        guard !playWhenReady else { return false }
        // Audio that is gone stays a failure until Play.
        if entryID == target.id, case .failed = state, !hasPlayableFile(target) { return false }
        if hasPlayed { return holdsText(of: target) }
        guard readers.contains(target.id) else { return false }
        return entryID == target.id ? player != nil || liveSpeech != nil : hasPlayableFile(target)
    }

    /// Positions the session, paused, at `offset` of the text of `target`, loading it if needed. On the word the audio
    /// is at, its exact seconds stay.
    /// - Parameters:
    ///   - named: the user chose the place; the start of a book chapter is then the start of its audio.
    ///   - exact: the seconds of the place, when they are known.
    /// - Returns: whether the audio moved.
    private func moveAudio(to target: Entry, offset: Int, named: Bool, exact: TimeInterval? = nil) -> Bool {
        let isHeld = entryID == target.id
        let isBook = target.folder?.kind == .book
        let toStart = named && offset == 0 && isBook
        if isHeld, let speech = liveSpeech {
            guard toStart || speech.wordOffset(near: offset) != speech.offset else { return false }
            moveSpeech(to: offset)
            return true
        }
        let hasFile = hasPlayableFile(target)
        let words = timings.words(of: target)
        let time = ReadingPosition.resumeTime(of: offset, in: words, includeLeadIn: isBook)
        if isHeld, player != nil, hasFile {
            if toStart {
                moveFile(to: 0)
                return true
            }
            let spoken = audioTextOffset(of: target, at: currentTime)
            guard let time,
                ReadingPosition.time(of: offset, in: words) != ReadingPosition.time(of: spoken, in: words)
            else { return false }
            moveFile(to: time)
            return true
        }
        let played = hasPlayed
        if hasFile {
            load(target.id, at: exact ?? time)
        } else {
            chosenOffset = (target.id, offset, false, target.textIdentity)
            if !isHeld || state != .waiting { load(target.id, at: 0) }
        }
        hasPlayed = played
        return true
    }

    /// Play in the reader of `id`, which shows `offset`: from there, or from the exact seconds when the audio is at
    /// that word already. Nil when the reader has no place of its own: from where the session is.
    func play(_ id: UUID, shownAt offset: Int?) {
        guard let offset, let target = entry(with: id), !(entryID == id && playWhenReady) else {
            play(id)
            return
        }
        cancelReading()
        if moveAudio(to: target, offset: offset, named: false) { forgetMoves() }
        play()
    }

    /// The user chose another place: a move in progress has nowhere to go back to.
    private func forgetMoves() {
        unplayableWhileAdvancing = nil
        advanceOrigin = nil
        manualMove = nil
        skippedTitle = nil
    }

    private func setBookPlace(chapter: Entry, offset: Int) {
        guard let folder = chapter.folder, folder.kind == .book, chapter.isPrimary else { return }
        folder.setReadingPlace(chapter: chapter, offset: offset)
        if folder.id == entry?.folder?.id { knownBookPlace = folder.readingPlace }
    }

    /// The mini-player's close button: saves the position and ends the session, whatever it does.
    func dismiss() {
        guard state != .idle else { return }
        settleReading()
        pause()
        forgetLastEntry()
        stop()
        // An open reader of another entry gets the player.
        prepareLastReader()
    }

    /// Stops playback and releases the audio session and the lock-screen controls, forgetting the entry that played
    /// last. For erasing the library: nothing of the session reads or writes the store afterwards. The position is
    /// not saved.
    func shutDown() {
        forgetLastEntry()
        stop()
        readers.removeAll()
        cues.removeAll()
    }

    /// The entry the session holds, for screens that show it.
    var currentEntry: Entry? { entry }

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
        if time != nil { cancelReading() } else { settleReading() }
        if entryID != id || (player == nil && (liveSpeech == nil || time != nil)) {
            load(id, at: time)
        } else if let time {
            seek(to: time)
        } else if state == .finished {
            seek(to: 0)
        }
        play()
    }

    /// Starts speech at a projected UTF-16 offset, or holds it while waiting for alignment.
    func play(_ id: UUID, fromTextOffset offset: Int, tappedWord: Bool = false) {
        cancelReading()
        if entryID == id, liveSpeech != nil {
            seekSpeech(to: offset)
            liveSpeech?.tappedWord = tappedWord
            play()
            return
        }
        chosenOffset = (id, offset, tappedWord, entry(with: id)?.textIdentity)
        if entryID == id, player != nil, let entry, !hasPlayableFile(entry) {
            // A prepared item can outlive its file.
            load(id)
            play()
        } else {
            play(id, at: 0)
        }
    }

    func play() {
        settleReading()
        guard let entryID else { return }
        if player == nil && liveSpeech == nil && state != .waiting { load(entryID) }
        // The user chose this entry, even if its audio fails.
        hasPlayed = true
        skippedTitle = nil
        unplayableWhileAdvancing = nil
        advanceOrigin = nil
        manualMove = nil
        restingFinished = false
        if let liveSpeech {
            guard !playWhenReady else {
                enterBookPlace(of: entryID)
                return
            }
            playWhenReady = true
            claimNowPlaying()
            playSpeech(liveSpeech)
            noteListened(entryID)
            return
        }
        if state == .waiting {
            // The audio may have arrived while the session held another entry: nothing will announce it again.
            if let entry, hasPlayableFile(entry) {
                playWhenReady = true
                noteListened(entryID)
                claimNowPlaying()
                load(entryID)
            } else {
                waitForAudio()
            }
            return
        }
        guard let player, !playWhenReady else { return }
        // Play on an entry that ended starts it again.
        if state == .finished {
            seek(player, to: 0)
            state = .ready
        }
        playWhenReady = true
        lastSaveDate = .now
        noteListened(entryID)
        isAtStart = false
        audioSessionHeld = true
        #if os(iOS)
            let activation = AudioSessionController.shared.acquire(audioSessionToken)
        #endif
        claimNowPlaying()
        player.play()
        player.rate = rate
        #if os(iOS)
            reconcile(activation)
        #endif
        updateNowPlaying()
    }

    func pause() {
        #if os(iOS)
            resumeAfterInterruption = false
        #endif
        guard playWhenReady else { return }
        discardPreparation()
        player?.pause()
        if let liveSpeech {
            liveSpeech.pause()
            currentTime = Double(liveSpeech.buffer.position) / SpeechOutput.sampleRate
        }
        playWhenReady = false
        // A position that arrived while playing loses to this save, however little was played since.
        // The pause is the last save of the listening that held the book's place, though the wish to play is gone.
        let arrived = entry.map { $0.positionStamp != knownStamp || $0.folder?.readingPlace != knownBookPlace }
        knownBookPlace = entry?.folder?.readingPlace
        savePosition(force: arrived ?? false, movesBookPlace: true)
        updateNowPlaying()
    }

    func togglePlayback() {
        if playWhenReady { pause() } else { play() }
    }

    func skip(by seconds: TimeInterval) {
        settleReading()
        guard let speech = liveSpeech else {
            seek(to: currentTime + seconds)
            return
        }
        let frame = speech.buffer.position + Int((seconds * SpeechOutput.sampleRate).rounded())
        if speech.seek(to: frame) {
            didSeekSpeech()
        } else {
            seekSpeech(to: speech.estimatedOffset(after: seconds))
        }
    }

    func seekSpeech(to proposed: Int) {
        guard liveSpeech != nil else { return }
        moveSpeech(to: proposed)
        didSeekSpeech()
    }

    /// Positions the speech at a word of its text. Paused, it makes nothing until Play.
    private func moveSpeech(to proposed: Int) {
        guard let speech = liveSpeech, let entry else { return }
        let offset = speech.wordOffset(near: proposed)
        let token = speech.buffer.timedWords.first { NSLocationInRange(offset, $0.nsRange) }
        // The start of the text includes the pause before its first word.
        let atStart = proposed <= 0 && speech.startsWithChapter
        let frame = atStart ? 0 : token.map { Int(($0.startTime * SpeechOutput.sampleRate).rounded(.up)) }
        if let frame, speech.seek(to: frame) {
            speechMoved()
            return
        }
        stopSpeech()
        startSpeech(entry, settings: speech.settings, offset: offset)
        speechMoved()
    }

    private func speechMoved() {
        guard let liveSpeech else { return }
        liveSpeech.tappedWord = false
        isAtStart = false
        currentTime = Double(liveSpeech.buffer.position) / SpeechOutput.sampleRate
    }

    private func didSeekSpeech() {
        guard liveSpeech != nil else { return }
        cancelReading()
        speechMoved()
        savePosition(force: true, movesBookPlace: hasPlayed)
        notePausedMove()
        updateNowPlaying()
    }

    /// What the system's Next and Previous commands are offered as; read by tests.
    var nowPlayingCanSeek: Bool { nowPlaying.canSeek }
    var nowPlayingCanGoNext: Bool { nowPlaying.canGoNext }
    var nowPlayingCanGoPrevious: Bool { nowPlaying.canGoPrevious }

    /// Whether the folder has an entry to play in `direction`: the one Next or Previous would move to. In a book
    /// that includes a chapter without audio, which the session then waits at.
    func hasNeighbour(_ direction: PlaybackDirection) -> Bool {
        let neighbours = neighbours
        return direction == .forward ? neighbours.forward : neighbours.backward
    }

    private var neighbours: (backward: Bool, forward: Bool) {
        guard let moveOrigin, let folder = entry(with: moveOrigin)?.folder else { return (false, false) }
        return NextEntry.directions(
            from: playbackCandidates(in: folder), around: moveOrigin,
            policy: folder.kind == .book ? .book : .collection)
    }

    /// The chapter Next and Previous count from: the one just scrolled to, which they take first, or the held one.
    private var moveOrigin: UUID? {
        if let id = pendingReading?.place.chapter, id != entryID, let target = entry(with: id), textLeads(target) {
            return id
        }
        return entryID
    }

    /// Whether Next or Previous apply in the player bar of `id`. Screens ask many times a second, so this reads what
    /// `refreshCommandAvailability` keeps and does not go through the folder.
    func canMove(_ direction: PlaybackDirection, from id: UUID) -> Bool {
        guard id == entryID || id == pendingReading?.place.chapter, id == moveOrigin else { return false }
        return direction == .forward ? nowPlaying.canGoNext : nowPlaying.canGoPrevious
    }

    /// Moves to the next entry. Playing continues and a pause stays; `finishedAt` is not set. Nothing happens on
    /// the last entry. Works whether or not the folder has continuous playback. In a book the chapter opens at its
    /// beginning, in a collection at its saved position. Screens go through `requestMove`, which asks first when a
    /// book move would leave a chapter that is listened to.
    func next() {
        settleReading()
        guard let entryID, let target = neighbour(of: entryID, .forward) else { return }
        moveManually(to: target, .forward)
    }

    /// Moves to the previous entry, with playing or pausing as it was. Nothing happens on the first entry. It never
    /// restarts the current entry. In a book the chapter opens at its beginning, in a collection at its saved
    /// position.
    func previous() {
        settleReading()
        guard let entryID, let target = neighbour(of: entryID, .backward) else { return }
        moveManually(to: target, .backward)
    }

    // MARK: - Moving by the user's choice

    /// A move between chapters of a book that waits for the user's answer.
    struct PendingMove: Equatable {
        let direction: PlaybackDirection
        /// The session's chapter when it was asked: an answer for another chapter is stale.
        let chapter: UUID?
    }

    /// The move the user must still confirm: set while the screens show the question.
    private(set) var pendingMove: PendingMove?

    /// How far into a book chapter a move needs the user's confirmation: this share of the chapter or more.
    nonisolated static let confirmationProgress = 0.01

    nonisolated static func movingNeedsConfirmation(progress: Double) -> Bool {
        progress >= confirmationProgress
    }

    /// How far the session is in the chapter it holds, 0...1: audio time in the audio, the spoken or chosen place in
    /// the text of a chapter that is streamed or waits for its audio.
    var chapterProgress: Double {
        guard let entry else { return 0 }
        if let liveSpeech { return Self.share(liveSpeech.offset, of: liveSpeech.length) }
        if state == .waiting {
            return Self.share(waitingOffset(for: entry), of: entry.projection.text.utf16.count)
        }
        guard let duration, duration > 0 else {
            // Just loaded, the audio does not know its length yet; the text does.
            return Self.share(
                audioTextOffset(of: entry, at: currentTime), of: timings.text(of: entry).text.utf16.count)
        }
        return min(1, max(0, currentTime / duration))
    }

    /// `part` of `whole`, 0...1.
    nonisolated static func share(_ part: Int, of whole: Int) -> Double {
        whole > 0 ? min(1, max(0, Double(part) / Double(whole))) : 0
    }

    /// Next or Previous pressed on screen. A collection moves at once. A book moves at once from the start of its
    /// chapter, and otherwise asks first (`pendingMove`), because the move opens the other chapter at its
    /// beginning. Nothing is asked when there is nowhere to go.
    /// - Returns: whether the session moved.
    @discardableResult
    func requestMove(_ direction: PlaybackDirection) -> Bool {
        settleReading()
        guard hasNeighbour(direction) else { return false }
        if entry?.folder?.kind == .book, Self.movingNeedsConfirmation(progress: chapterProgress) {
            pendingMove = PendingMove(direction: direction, chapter: entryID)
            return false
        }
        move(direction)
        return true
    }

    /// The user confirmed the pending move.
    /// - Returns: whether the session moved, which the screens follow.
    @discardableResult
    func confirmPendingMove() -> Bool {
        guard let pending = pendingMove else { return false }
        pendingMove = nil
        guard pending.chapter == entryID, hasNeighbour(pending.direction) else { return false }
        move(pending.direction)
        return true
    }

    /// The user declined, or the question went stale: the chapter, the position and playing or pausing stay as they
    /// were.
    func cancelPendingMove() {
        pendingMove = nil
    }

    private func move(_ direction: PlaybackDirection) {
        if direction == .forward { next() } else { previous() }
    }

    /// A book opens a chapter that playback reaches by a move or by itself at its beginning, whatever place it had.
    private func startAtBeginningIfBook(_ id: UUID) {
        guard let target = entry(with: id), target.folder?.kind == .book else { return }
        target.restartPlace()
        cues[id] = 0
        saveContext("the start of the chapter")
    }

    /// The entry Next or Previous reaches from `id`, by the folder's policy: a collection skips entries without
    /// audio; a book skips auxiliary chapters and those without text, and stops at a chapter without audio.
    private func neighbour(of id: UUID, _ direction: PlaybackDirection, passedOver: Set<UUID> = []) -> UUID? {
        switch choice(after: id, direction, passedOver: passedOver) {
        case .play(let target), .wait(for: let target): target
        case .none: nil
        }
    }

    private func choice(after id: UUID, _ direction: PlaybackDirection, passedOver: Set<UUID> = []) -> NextEntry {
        guard let folder = entry(with: id)?.folder else { return .none }
        return NextEntry.choose(
            from: playbackCandidates(in: folder, passedOver: passedOver), after: id, direction: direction,
            policy: folder.kind == .book ? .book : .collection)
    }

    private func playbackCandidates(in folder: Folder, passedOver: Set<UUID> = []) -> [PlaybackCandidate] {
        folder.entries.filter { !$0.isDeleted }.map { entry in
            PlaybackCandidate(
                id: entry.id, createdAt: entry.createdAt, sortOrder: entry.sortOrder,
                hasAudio: !passedOver.contains(entry.id) && self.hasPlayableFile(entry), isPrimary: entry.isPrimary,
                hasText: entry.renderedTextLength != 0)
        }
    }

    /// Like an automatic advance, an entry that does not load is passed over in the same direction and noted, so
    /// the system controls and the audio session survive it; with nothing playable left the session goes back to
    /// where it was. Only an explicit Play of an entry shows its failure.
    private func moveManually(to id: UUID, _ direction: PlaybackDirection) {
        // A move made while another is still loading keeps the place the first one started from.
        let origin = manualMove?.origin ?? entryID
        let time = manualMove?.time ?? currentTime
        if let origin { manualMove = ManualMove(origin: origin, time: time, direction: direction) }
        unplayableWhileAdvancing = []
        advanceOrigin = nil
        skippedTitle = nil
        startAtBeginningIfBook(id)
        // The user's wish to play carries over: Next while playing plays, on a pause it loads paused.
        load(id, keepingPlayback: true)
        hasPlayed = true
        noteListened(id)
        // The user chose this chapter, also on a pause.
        enterBookPlace(of: id, whilePaused: true)
        notePausedMove()
    }

    /// Seeks to `time`, clamped to the audio. The time is on the scale of the audio that is loaded, as the progress bar
    /// and the Lock Screen show it, so a place just scrolled to, which may be in another chapter, is dropped. A skip
    /// counts from that place instead.
    func seek(to time: TimeInterval) {
        guard player != nil else { return }
        cancelReading()
        moveFile(to: time)
        // The user moved the audio, so a paused book is now read from there too. A preview moves nothing.
        savePosition(movesBookPlace: hasPlayed)
        notePausedMove()
        updateNowPlaying()
    }

    private func moveFile(to time: TimeInterval) {
        guard let player else { return }
        startedFromSavedPosition = false
        // The user moved inside the entry the session went back to, so it is no longer resting at its end.
        restingFinished = false
        seek(player, to: max(0, min(time, duration ?? .infinity)))
        // Moving inside an entry that ended does not unfinish it; the session is simply positioned again.
        if state == .finished { state = .ready }
        isAtStart = false
    }

    /// Writes the position to the loaded entry, if it moved since it was last read or written.
    /// - Parameter expected: the load generation the caller started with; a save that outlived it is dropped, so
    ///   a late one from earlier audio cannot land on the current one.
    /// - Parameter force: write even when the position did not move.
    /// - Parameter movesBookPlace: whether the save also moves the book's reading place; by default while the
    ///   session intends to play (`playWhenReady`). Streams use the offset of the last word heard.
    func savePosition(generation expected: Int? = nil, force: Bool = false, movesBookPlace: Bool? = nil) {
        if let expected, expected != generation { return }
        guard let entry else { return }
        if let liveSpeech {
            // A paused stream does not move by itself: another place in the entry is where the user read on to.
            guard force || ((playWhenReady || movesBookPlace == true) && entry.readingPlace != liveSpeech.offset)
            else { return }
            entry.recordReadingPlace(offset: liveSpeech.offset)
        } else {
            guard player != nil, force || abs(currentTime - savedTime) > 0.1 else { return }
            entry.recordPosition(
                seconds: currentTime, duration: duration, words: { timings.words(of: entry) },
                text: { timings.text(of: entry) })
            savedTime = currentTime
        }
        if movesBookPlace ?? playWhenReady, let offset = entry.position.textOffset {
            setBookPlace(chapter: entry, offset: offset)
        }
        knownStamp = entry.positionStamp
        // Not left to autosave: a killed app must not lose what was saved here.
        do {
            try context.save()
        } catch {
            print("❌ PlaybackSession: couldn't save the position: \(error)")
        }
    }

    /// The periodic save while playing: once `saveInterval` of wall time has passed since the last one.
    func savePositionIfDue(at now: Date = .now, generation expected: Int) {
        guard playWhenReady, now.timeIntervalSince(lastSaveDate) >= Self.saveInterval else { return }
        savePosition(generation: expected)
        lastSaveDate = now
    }

    /// The app moved between foreground and background.
    func sceneDidChange(to phase: ScenePhase) {
        switch phase {
        case .background:
            settleReading()
            savePosition()
        #if os(iOS)
            case .active: sceneDidBecomeActive()
        #endif
        default: break
        }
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
    /// - Parameter keepingPlayback: the user's wish to play carries over to the new entry, as at an automatic
    ///   advance; otherwise moving to another entry pauses.
    private func load(_ id: UUID, at time: TimeInterval? = nil, keepingPlayback: Bool = false) {
        if entryID != id {
            // An answer to a question about another chapter is stale.
            cancelPendingMove()
            savePosition()
            if !keepingPlayback { pause() }
            hasPlayed = false
        }
        if chosenOffset?.entryID != id { chosenOffset = nil }
        let usePrepared =
            keepingPlayback && playWhenReady && preparedTarget?.id == id
            && preparedTarget == nextTarget()
        let readyFile = usePrepared && preparedFile?.currentItem?.status != .failed ? preparedFile : nil
        let readySpeech = usePrepared ? preparedSpeech : nil
        if usePrepared { preparedSpeech = nil }
        teardownPlayer()
        restingFinished = false
        entryID = id
        knownBookPlace = entry?.folder?.readingPlace
        let cue = cues.removeValue(forKey: id)
        guard let entry, let url = AudioLibrary.existingFile(for: entry) else {
            if let entry, waitsWithoutFile(entry) {
                knownStamp = entry.positionStamp
                // A book does not skip a chapter without audio: it waits there. An entry outside books is spoken.
                enterWaiting(prepared: readySpeech)
            } else {
                fail(.missing)
            }
            return
        }
        state = .preparing
        let current = generation
        let player = readyFile ?? AVPlayer(url: url)
        guard let item = player.currentItem else {
            loadFailed()
            return
        }
        self.player = player

        item.publisher(for: \.duration)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] time in
                guard let self, current == self.generation else { return }
                self.duration = time.seconds.isFinite ? time.seconds : nil
                if let duration = self.duration, let player = self.player {
                    if self.startedFromSavedPosition, self.currentTime >= duration - Self.endTolerance {
                        // A position at the end, which is what a natural end saves: start over.
                        self.seek(player, to: 0)
                        self.savedTime = 0
                        self.isAtStart = !self.playWhenReady
                    } else if self.currentTime > duration {
                        // The starting place was chosen before the end of the audio was known.
                        self.seek(player, to: duration)
                    }
                    self.startedFromSavedPosition = false
                }
                self.updateNowPlaying()
            }
            .store(in: &itemSubscriptions)
        item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self, current == self.generation else { return }
                switch status {
                case .readyToPlay:
                    self.state = self.restingFinished ? .finished : .ready
                    self.unplayableWhileAdvancing = nil
                    self.advanceOrigin = nil
                    self.manualMove = nil
                case .failed:
                    self.teardownPlayer()
                    self.loadFailed()
                default: break
                }
            }
            .store(in: &itemSubscriptions)

        let chosen = time ?? cue
        startedFromSavedPosition = chosen == nil
        knownStamp = entry.positionStamp
        lastSaveDate = .now
        let saved = entry.startTime(words: { timings.words(of: entry) }, text: { timings.text(of: entry) })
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
                    // Paused, the audio stays where it was sought. The report can be from before the seek, with no
                    // later one to correct it, or rounded to just before the word.
                    guard self.playWhenReady else { return }
                    // Ignore stale pre-seek times; give up waiting after the deadline.
                    guard abs(time.seconds - target) < 0.25 || Date() > self.seekDeadline else { return }
                    self.seekTarget = nil
                }
                self.currentTime = time.seconds
                if let duration = self.duration {
                    self.prepareNext(remaining: (duration - time.seconds) / Double(self.rate))
                }
                self.correctNowPlayingDrift()
                self.savePositionIfDue(generation: current)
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
            // A waiting session let the audio session go; one that advanced from playing still holds it.
            audioSessionHeld = true
            #if os(iOS)
                let activation = AudioSessionController.shared.acquire(audioSessionToken)
            #endif
            player.play()
            player.rate = rate
            #if os(iOS)
                reconcile(activation)
            #endif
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

    /// Within this many seconds of the end, a saved position means the entry starts over.
    static let endTolerance: TimeInterval = 0.5

    private func didPlayToEnd() {
        guard state == .ready || state == .preparing else { return }
        let wanted = playWhenReady
        let spokenLength = liveSpeech?.length
        stopSpeech(keepingPreparation: true)
        seekTarget = nil
        if let duration { currentTime = duration }
        isAtStart = false
        if let entry {
            // One date for both fields, in one save with the position.
            entry.markFinished()
            if let spokenLength {
                entry.recordReadingPlace(offset: spokenLength)
                saveContext("the end of the spoken chapter")
            } else {
                savePosition(force: true)
            }
            if wanted { placeBookAtEnd(after: entry) }
        }
        guard entry?.folder?.continuousPlayback == true, let entryID else {
            finish()
            return
        }
        unplayableWhileAdvancing = []
        advanceOrigin = entryID
        skippedTitle = nil
        advance(after: entryID, keepingPlayback: wanted)
    }

    /// The entry ended and nothing follows.
    private func finish() {
        discardPreparation()
        unplayableWhileAdvancing = nil
        advanceOrigin = nil
        playWhenReady = false
        state = .finished
        updateNowPlaying()
    }

    /// Moves to the entry that follows `id` in its folder, by the order as it is now and the folder's policy.
    /// In a collection, entries whose audio did not load during this advance are passed over.
    private func advance(after id: UUID, keepingPlayback: Bool) {
        guard entry(with: id)?.folder != nil else {
            nothingToAdvanceTo(from: id)
            return
        }
        let next: UUID
        switch choice(
            after: id, manualMove?.direction ?? .forward, passedOver: unplayableWhileAdvancing ?? [])
        {
        case .play(let target), .wait(for: let target): next = target
        case .none:
            nothingToAdvanceTo(from: id)
            return
        }
        if manualMove == nil { startAtBeginningIfBook(next) }
        load(next, keepingPlayback: keepingPlayback)
        // The user chose to listen, and this is where it went.
        hasPlayed = true
        noteListened(next)
    }

    /// Hold a preview without audio. Only a request to play starts work.
    private func enterWaiting(prepared: LiveSpeech? = nil) {
        state = .waiting
        unplayableWhileAdvancing = nil
        advanceOrigin = nil
        manualMove = nil
        startedFromSavedPosition = false
        // Keep the audio session across a prepared handoff.
        if prepared == nil { releaseAudioSession() }
        if playWhenReady { startWaiting(prepared: prepared) }
        updateNowPlaying()
        trackWaitingProgress()
    }

    // MARK: - Waiting for audio

    /// What the waiting chapter's audio is doing, for the screens: its job's progress or reason, and what the user
    /// can do. Nil unless the session waits.
    var waitingStatus: WaitingStatus? {
        guard state == .waiting, let entry else { return nil }
        if let liveSpeech {
            let engine = liveSpeech.settings.engine
            if queue.work.modelAvailable(engine) {
                return WaitingStatus(decision: .stream, fraction: nil)
            }
            let reason = "\(engine.title) is not installed"
            return WaitingStatus(decision: .blocked(reason), fraction: nil)
        }
        let job = queue.job(for: entry.id)
        let decision = decision(for: entry, job: job)
        let progress = queue.work.progress(of: entry.id)
        return WaitingStatus(
            decision: decision, fraction: job?.state == .running ? progress?.fraction ?? 0 : nil,
            aligning: job?.intent == .align, syncObstacle: FolderSyncController.shared.audioObstacle)
    }

    private func decision(for entry: Entry, job: AudioJob?) -> PlayDecision {
        PlayDecision.decide(
            fileHere: hasPlayableFile(entry), audioHash: entry.audioHash, localState: entry.localAudioState,
            source: entry.audioSource, chosenFileHere: queue.chosenFile(for: entry.id) != nil,
            job: job.map { ($0.state, $0.message) })
    }

    // MARK: - Continuous book playback

    private struct NextTarget: Equatable {
        enum Source: Equatable {
            case file(URL, revision: Int)
            case speech(BookSpeechSettings, TextIdentity, offset: Int)
        }
        let id: UUID
        let source: Source
    }

    @ObservationIgnored private var checkedNext = false
    @ObservationIgnored private var preparedTarget: NextTarget?
    @ObservationIgnored private(set) var preparedSpeech: LiveSpeech?
    @ObservationIgnored private(set) var preparedFile: AVPlayer?

    private func nextTarget() -> NextTarget? {
        guard let entryID, let folder = entry?.folder, folder.kind == .book, folder.continuousPlayback,
            let id = neighbour(of: entryID, .forward), let next = entry(with: id)
        else { return nil }
        if let url = AudioLibrary.existingFile(for: next) {
            return NextTarget(id: id, source: .file(url, revision: AudioLibrary.revision(of: id)))
        }
        guard next.audioSource == .book, let settings = folder.speechSettings,
            queue.work.modelAvailable(settings.engine)
        else { return nil }
        return NextTarget(id: id, source: .speech(settings, next.textIdentity, offset: 0))
    }

    private func prepareNext(remaining: TimeInterval) {
        guard playWhenReady, remaining > 0 else { return }
        // A rewind or rate change can take the listener out of the preparation window.
        if remaining > 30 {
            if checkedNext { discardPreparation() }
            return
        }
        guard !checkedNext else { return }
        checkedNext = true
        guard let target = nextTarget() else { return }
        preparedTarget = target
        switch target.source {
        case .file(let url, _):
            preparedFile = AVPlayer(url: url)
        case .speech(let settings, _, let offset):
            guard let next = entry(with: target.id) else { return }
            let text = next.projection.text
            guard !text.isEmpty else { return }
            guard let speech = try? LiveSpeech(text: text, offset: offset, settings: settings, synthesize: synthesize)
            else { return }
            preparedSpeech = speech
            speech.player.setRate(rate)
            speech.prepare(work: queue.work) { [weak self, weak speech] error in
                guard let self, let speech else { return }
                if self.liveSpeech === speech {
                    self.speechFailed(error)
                } else if self.preparedSpeech === speech {
                    // A speculative failure must not interrupt the current chapter.
                    speech.stop()
                    self.preparedSpeech = nil
                }
            }
            liveSpeech?.yieldToNextChapter()
        }
    }

    private func validatePreparation() {
        if checkedNext, preparedTarget != nextTarget() { discardPreparation() }
    }

    private func discardPreparation() {
        preparedSpeech?.stop()
        preparedSpeech = nil
        preparedFile = nil
        preparedTarget = nil
        checkedNext = false
    }

    // MARK: - Live chapter speech

    private func startSpeech(_ entry: Entry, settings: BookSpeechSettings, offset: Int) {
        let text = timings.text(of: entry).text
        guard !text.isEmpty else {
            fail(.unplayable)
            return
        }
        do {
            let speech = try LiveSpeech(text: text, offset: offset, settings: settings, synthesize: synthesize)
            attachSpeech(speech, to: entry)
        } catch {
            speechFailed(error)
        }
    }

    private func attachSpeech(_ speech: LiveSpeech, to entry: Entry) {
        currentTime = 0
        knownStamp = entry.positionStamp
        liveSpeech = speech
        speech.tappedWord = chosenOffset?.tappedWord ?? false
        chosenOffset = nil
        speech.player.setRate(rate)
        if playWhenReady { playSpeech(speech) }
    }

    private func playSpeech(_ speech: LiveSpeech) {
        lastSaveDate = .now
        state = queue.work.modelAvailable(speech.settings.engine) ? .preparing : .waiting
        if state == .waiting { trackWaitingProgress() }
        var needsActivation = true
        speech.play(work: queue.work) { [weak self, weak speech] in
            guard let self, let speech, self.liveSpeech === speech, self.playWhenReady else { return }
            do {
                if needsActivation, !speech.buffer.available.isEmpty {
                    needsActivation = false
                    self.audioSessionHeld = true
                    #if os(iOS)
                        self.reconcile(AudioSessionController.shared.acquire(self.audioSessionToken))
                    #endif
                }
                if try speech.tick() {
                    self.didPlayToEnd()
                    return
                }
                if let remaining = speech.remainingTime {
                    self.prepareNext(remaining: remaining)
                    if self.preparedSpeech == nil { speech.reclaimIfNeeded(work: self.queue.work) }
                }
                self.currentTime = Double(speech.buffer.position) / SpeechOutput.sampleRate
                self.savePositionIfDue(generation: self.generation)
                self.correctNowPlayingDrift()
                let next: State
                if speech.player.playing {
                    next = .ready
                    self.isAtStart = false
                } else if case .blocked = self.queue.work.status(of: speech.key) {
                    next = .waiting
                } else {
                    next = .preparing
                }
                if self.state != next {
                    self.state = next
                    self.trackWaitingProgress()
                    self.updateNowPlaying()
                }
            } catch { self.speechFailed(error) }
        } failed: { [weak self, weak speech] error in
            guard let self, let speech, self.liveSpeech === speech else { return }
            self.speechFailed(error)
        }
        updateNowPlaying()
    }

    private func speechFailed(_ error: Error) {
        print("PlaybackSession: speech failed: \(error)")
        stopSpeech()
        fail(.unplayable)
    }

    private func stopSpeech(keepingPreparation: Bool = false) {
        if !keepingPreparation { discardPreparation() }
        guard let liveSpeech else { return }
        liveSpeech.stop()
        self.liveSpeech = nil
    }

    /// An explicit choice, including the beginning, takes precedence over the chapter's saved place.
    private func waitingOffset(for entry: Entry) -> Int {
        if let chosenOffset, chosenOffset.entryID == entry.id { return chosenOffset.offset }
        return entry.readingPlace ?? 0
    }

    private func startWaiting(prepared: LiveSpeech? = nil) {
        guard let entry else { return }
        let job = queue.job(for: entry.id)
        switch decision(for: entry, job: job) {
        case .stream:
            guard let settings = entry.liveSpeechSettings(defaults: defaults) else { return }
            let offset = waitingOffset(for: entry)
            if let prepared {
                attachSpeech(prepared, to: entry)
            } else {
                startSpeech(entry, settings: settings, offset: offset)
            }
        case .waitForJob:
            if let job { queue.raise(job, to: .listen) }
        case .align:
            queue.enqueue(entry, intent: .align, priority: .listen)
        default: break
        }
        scheduleQueueSync()
    }

    /// Retry, fetch or align on the waiting chapter, as the user chose.
    func performWaitingAction(_ action: WaitingStatus.Action) {
        guard let entry, state == .waiting, liveSpeech == nil else { return }
        switch action {
        case .retry:
            queue.retry(entry.id)
            if let job = queue.job(for: entry.id) { queue.raise(job, to: .listen) }
        case .align:
            queue.enqueue(entry, intent: .align, priority: .listen)
        case .fetch:
            AudioLibrary.requestFetch(of: entry)
            saveContext("the request for the freed audio")
        }
        scheduleQueueSync()
        updateNowPlaying()
    }

    func syncQueue() {
        let waitingForFile = state == .waiting && playWhenReady && entry?.audioSource == .userFile
        queue.setListening(waitingForFile ? entryID : nil)
    }

    private func scheduleQueueSync() {
        guard !queueSyncScheduled else { return }
        queueSyncScheduled = true
        Task { @MainActor [weak self] in
            self?.queueSyncScheduled = false
            self?.syncQueue()
        }
    }

    /// Keeps Now Playing's line in step with the job's progress while the session waits.
    private func trackWaitingProgress() {
        // One chain: entering the waiting state again must not add another.
        guard state == .waiting, !tracksWaitingProgress else { return }
        tracksWaitingProgress = true
        withObservationTracking {
            _ = waitingStatus
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.tracksWaitingProgress = false
                guard self.state == .waiting else { return }
                self.updateNowPlaying()
                self.trackWaitingProgress()
            }
        }
    }

    /// Play from a preview starts speech or waits for the user’s file.
    private func waitForAudio() {
        guard !playWhenReady, let entryID else { return }
        playWhenReady = true
        startWaiting()
        guard playWhenReady else { return }
        noteListened(entryID)
        claimNowPlaying()
        updateNowPlaying()
    }

    /// The user listens to the entry, or the session moved to it for them: it is what a relaunch brings back and,
    /// in its folder, the chapter "Resume" opens.
    private func noteListened(_ id: UUID) {
        defaults.set(id.uuidString, forKey: Self.lastEntryKey)
        setLastEntry(id, in: entry(with: id)?.folder)
        enterBookPlace(of: id)
    }

    /// Playback enters a chapter of a book: the book's reading place goes where the audio is in its text. Only while the session intends to play, unless the user chose the
    /// chapter.
    private func enterBookPlace(of id: UUID, whilePaused: Bool = false) {
        guard playWhenReady || whilePaused, entryID == id, let entry, entry.isPrimary, entry.folder?.kind == .book
        else { return }
        setBookPlace(chapter: entry, offset: audioTextOffset(of: entry, at: currentTime))
        saveContext("the book's reading place")
    }

    /// The last primary chapter of a book with text played to its end: the reading place is the end of the book, with or
    /// without word timings.
    private func placeBookAtEnd(after entry: Entry) {
        guard entry.isPrimary, let folder = entry.folder, folder.kind == .book,
            folder.primaryChapters.last(where: { $0.renderedTextLength != 0 })?.id == entry.id
        else { return }
        setBookPlace(chapter: entry, offset: .max)
        saveContext("the book's reading place")
    }

    private func saveContext(_ what: String) {
        do {
            try context.save()
        } catch {
            print("❌ PlaybackSession: couldn't save \(what): \(error)")
        }
    }

    /// Whether the session intends to play a chapter of the book: playing, or waiting for a chapter's audio. While
    /// it does, reading elsewhere in the book does not move the book's reading place.
    func intendsToPlay(in folder: Folder) -> Bool {
        playWhenReady && entry?.folder?.id == folder.id
    }

    /// The text coordinate of `time` in the audio of `entry`: the word spoken then, or the end of the text when the
    /// audio has played through. The same place a save gives the
    /// reading place.
    func audioTextOffset(of entry: Entry, at time: TimeInterval) -> Int {
        if entry.id == entryID {
            if let liveSpeech { return liveSpeech.offset }
            if state == .waiting { return waitingOffset(for: entry) }
        }
        let words = timings.words(of: entry)
        var place = ReadingPosition()
        place.record(
            seconds: time, at: .now, audioHash: nil, duration: entryID == entry.id ? duration : nil,
            words: { words }, text: { timings.text(of: entry) })
        return place.textOffset ?? 0
    }

    /// Where the audio position lies in the text of the chapter the session holds. Nil when it holds none.
    var audioTextPlace: BookPlace? {
        guard let entry else { return nil }
        return BookPlace(chapter: entry.id, offset: audioTextOffset(of: entry, at: currentTime))
    }

    /// The user opened the entry to read it. It becomes the folder's place to resume only while nothing plays:
    /// listening to chapter 10 and rereading chapter 3 still resumes where playback is.
    func noteReading(_ entry: Entry) {
        // Only playback in the same folder holds the place: a podcast playing says nothing about this book.
        if playWhenReady, let folder = entry.folder, folder.id == self.entry?.folder?.id { return }
        setLastEntry(entry.id, in: entry.folder)
    }

    private func setLastEntry(_ id: UUID, in folder: Folder?) {
        // A book resumes at its reading place, which `savePosition` and `enterBookPlace` keep.
        guard let folder, folder.kind != .book, folder.lastEntryID != id else { return }
        folder.setLastEntry(id)
        do {
            try context.save()
        } catch {
            print("❌ PlaybackSession: couldn't save the chapter to resume: \(error)")
        }
    }

    private func nothingToAdvanceTo(from id: UUID) {
        if let move = manualMove {
            returnToOrigin(of: move)
        } else if let origin = advanceOrigin, origin != id {
            returnToEnd(of: origin)
        } else {
            finish()
        }
    }

    /// Next or Previous met only entries that do not load: back to the entry it started from, at the place it
    /// left, playing or paused as before. The session is neither finished nor moved to the end.
    private func returnToOrigin(of move: ManualMove) {
        manualMove = nil
        unplayableWhileAdvancing = nil
        load(move.origin, at: move.time, keepingPlayback: true)
        hasPlayed = true
        noteListened(move.origin)
    }

    /// Nothing playable follows entries that were skipped: the session rests, paused, at the end of the last
    /// entry that played, and that is the entry a relaunch brings back.
    private func returnToEnd(of id: UUID) {
        let end = entry(with: id)?.lastPosition
        load(id, at: end ?? 0)
        restingFinished = true
        hasPlayed = true
        noteListened(id)
        unplayableWhileAdvancing = nil
        advanceOrigin = nil
        playWhenReady = false
        state = .finished
        updateNowPlaying()
    }

    /// A chapter of a book is waited for, and an entry outside books is spoken.
    private func waitsWithoutFile(_ entry: Entry) -> Bool {
        entry.folder?.kind == .book || entry.liveSpeechSettings(defaults: defaults) != nil
    }

    private func hasPlayableFile(_ entry: Entry) -> Bool {
        AudioLibrary.existingFile(for: entry) != nil
    }

    /// The item could not be played. During an automatic advance that entry is skipped and noted; otherwise it is
    /// a failure the user sees.
    private func loadFailed() {
        // A book never skips a chapter: one that does not load is a failure the user sees.
        guard var passedOver = unplayableWhileAdvancing, let id = entryID, entry?.folder?.kind != .book else {
            fail(.unplayable)
            return
        }
        let wanted = playWhenReady
        passedOver.insert(id)
        unplayableWhileAdvancing = passedOver
        skippedTitle = entry?.title
        advance(after: id, keepingPlayback: wanted)
    }

    private func teardownPlayer() {
        generation += 1
        stopSpeech()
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
        discardPreparation()
        state = .failed(failure)
        playWhenReady = false
        releaseAudioSession()
        resignNowPlaying()
        refreshCommandAvailability()
    }

    /// Releases everything without saving the position.
    private func unload() {
        teardownPlayer()
        playWhenReady = false
        releaseAudioSession()
        resignNowPlaying()
    }

    private func stop() {
        cancelPendingMove()
        cancelReading()
        chosenOffset = nil
        knownBookPlace = nil
        unload()
        entryID = nil
        hasPlayed = false
        unplayableWhileAdvancing = nil
        advanceOrigin = nil
        manualMove = nil
        restingFinished = false
        skippedTitle = nil
        state = .idle
    }

    private func releaseAudioSession() {
        audioSessionHeld = false
        #if os(iOS)
            resumeAfterInterruption = false
            AudioSessionController.shared.release(audioSessionToken)
        #endif
    }

    // MARK: - Changes to the entry

    /// After every save of the main context, which is where sync, deletion and restores write.
    private func contextDidSave() {
        defer {
            refreshCommandAvailability()
            validatePreparation()
        }
        guard let entryID else { return }
        if AudioLibrary.entriesBeingStored.contains(entryID) {
            // The held audio is not the entry's any more: `audioDidChange` is next, and looks at the save after it.
            postponedSave = true
            return
        }
        guard let loaded = self.entry(with: entryID) else {
            if defaults.string(forKey: Self.lastEntryKey) == entryID.uuidString { forgetLastEntry() }
            stop()
            return
        }
        carryChosenOffset(of: loaded)
        if liveSpeech != nil { refreshSpeech(of: loaded) } else { adoptArrivedPosition(of: loaded) }
        adoptArrivedBookPlace(of: loaded)
    }

    /// An edit moves the place chosen in a chapter without audio with its text, and cleared the saved one.
    private func carryChosenOffset(of entry: Entry) {
        guard let chosen = chosenOffset, chosen.entryID == entry.id, let made = chosen.identity,
            made != entry.textIdentity
        else { return }
        let arrived = entry.readingPlace != nil
        chosenOffset = entry.currentOffset(of: chosen.offset, madeIn: made).map {
            (entry.id, $0, chosen.tappedWord, entry.textIdentity)
        }
        guard !arrived, let offset = chosenOffset?.offset else { return }
        entry.recordReadingPlace(offset: offset)
        setBookPlace(chapter: entry, offset: offset)
        knownStamp = entry.positionStamp
    }

    /// The book's reading place that arrived from elsewhere moves a paused session, also to another chapter. A place
    /// the user is just reading to is newer. The end of a chapter is where listening finished there, not a place to
    /// play from.
    private func adoptArrivedBookPlace(of held: Entry) {
        guard !playWhenReady, hasPlayed, pendingReading == nil, let folder = held.folder, folder.kind == .book,
            folder.readingPlace != knownBookPlace
        else { return }
        let known = knownBookPlace
        knownBookPlace = folder.readingPlace
        guard case .place(let chapter, let offset) = folder.placeResolution, let target = entry(with: chapter),
            offset < timings.text(of: target).text.utf16.count, known?.entryID != chapter || known?.offset != offset
        else { return }
        // The chapter's own position came with it, and has the exact seconds.
        let words = timings.words(of: target)
        let exact =
            target.readingPlace == offset
            ? target.startTime(words: { words }, text: { timings.text(of: target) }) : nil
        guard moveAudio(to: target, offset: offset, named: false, exact: exact) else { return }
        forgetMoves()
        if target.id != held.id { noteListened(target.id) }
        notePausedMove()
        updateNowPlaying()
    }

    /// One choice writes several values, each announced on its own: they are read together, once all are written.
    private func defaultsDidChange() {
        guard liveSpeech != nil, !speechRefreshScheduled else { return }
        speechRefreshScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            speechRefreshScheduled = false
            if let entry { refreshSpeech(of: entry) }
        }
    }

    /// Restarts the speech when what it speaks changed: the text, the voice or speed, or, while paused, the place.
    private func refreshSpeech(of entry: Entry) {
        guard let liveSpeech else { return }
        // Outside a book, audio known from a peer whose file is not here yet does not interrupt the speech.
        let current = entry.folder?.kind == .book ? nil : liveSpeech.settings
        guard entry.audioSource == .book, let settings = entry.liveSpeechSettings(defaults: defaults) ?? current
        else {
            load(entry.id)
            return
        }
        let text = timings.text(of: entry)
        // By UTF-16, as the offsets are: strings that differ only in normalization are equal to `==`.
        let edited = !text.text.utf16.elementsEqual(liveSpeech.text.utf16)
        let arrived = !playWhenReady && pendingReading == nil && entry.positionStamp != knownStamp
        let offset: Int
        if edited, !playWhenReady, let place = entry.readingPlace {
            // The new text came with a place made in it, such as a peer's: it stays as it is, with its date.
            offset = place
        } else if edited {
            offset = LiveSpeech.offset(liveSpeech.offset, in: liveSpeech.text, movedTo: text.text)
            entry.recordReadingPlace(offset: offset)
        } else {
            offset = arrived ? entry.readingPlace ?? 0 : liveSpeech.offset
        }
        guard
            edited || arrived || settings.voice != liveSpeech.settings.voice
                || settings.speed != liveSpeech.settings.speed
        else { return }
        stopSpeech()
        startSpeech(entry, settings: settings, offset: offset)
        if arrived, !edited { notePausedMove() }
        if !playWhenReady { updateNowPlaying() }
    }

    /// A position that arrived from elsewhere moves a session that is loaded but not playing, without starting
    /// it. A playing one ignores it: its next save wins.
    private func adoptArrivedPosition(of entry: Entry) {
        // A place the user is just reading to is newer.
        guard entry.positionStamp != knownStamp, !playWhenReady, pendingReading == nil else { return }
        if state == .waiting {
            knownStamp = entry.positionStamp
            guard entry.readingPlace != nil else { return }
            chosenOffset = nil
            notePausedMove()
            return
        }
        guard let player else { return }
        knownStamp = entry.positionStamp
        if state == .finished { state = .ready }
        let start = max(
            0, entry.startTime(words: { timings.words(of: entry) }, text: { timings.text(of: entry) }) ?? 0)
        guard abs(start - currentTime) > 0.1 else { return }
        seek(player, to: start)
        savedTime = start
        if start > 0 { isAtStart = false }
        notePausedMove()
        updateNowPlaying()
    }

    private func forgetLastEntry() {
        defaults.removeObject(forKey: Self.lastEntryKey)
    }

    private func audioDidChange(_ change: AudioLibrary.Change) {
        // Any entry of the folder may be the next one.
        defer {
            refreshCommandAvailability()
            validatePreparation()
        }
        if postponedSave, change.entryID == entryID {
            postponedSave = false
            // The text can have changed with the audio: the new timings find the chosen place only in the new text.
            if let entry { carryChosenOffset(of: entry) }
            // Loading the audio takes the book's place for known. One that came with the same save is still to be taken.
            let known = knownBookPlace
            defer {
                knownBookPlace = known
                contextDidSave()
            }
            takeChange(change)
        } else {
            takeChange(change)
        }
    }

    private func takeChange(_ change: AudioLibrary.Change) {
        // A place in the previous audio.
        cues[change.entryID] = nil
        guard change.entryID == entryID else {
            // An open reader whose entry just got audio, such as one generating it.
            if change.kind == .installed, readers.contains(change.entryID) { prepare(change.entryID) }
            return
        }
        switch change.kind {
        case .installed:
            // The installer left the position that suits the new audio, unless the user chose a place while
            // the chapter had none: then it starts there, by the new timings.
            var time: TimeInterval?
            if let liveSpeech, let entry {
                let text = timings.text(of: entry).text
                let isSameText = text.utf16.elementsEqual(liveSpeech.text.utf16)
                let offset =
                    isSameText
                    ? liveSpeech.offset : LiveSpeech.offset(liveSpeech.offset, in: liveSpeech.text, movedTo: text)
                time = ReadingPosition.resumeTime(
                    of: offset, in: timings.words(of: entry), includeLeadIn: !liveSpeech.tappedWord)
            } else if let chosen = chosenOffset, chosen.entryID == change.entryID, state == .waiting, let entry {
                time = ReadingPosition.resumeTime(
                    of: chosen.offset, in: timings.words(of: entry), includeLeadIn: !chosen.tappedWord)
            }
            chosenOffset = nil
            load(change.entryID, at: time)
        case .freed:
            // The file went; the chapter and its place stay. A book waits for it, as for any chapter without audio.
            load(change.entryID)
        case .removed:
            // A chapter that is waited for has no audio to lose.
            guard state != .waiting else { return }
            guard let entry, entry.liveSpeechSettings(defaults: defaults) != nil else {
                teardownPlayer()
                fail(.removed)
                return
            }
            // The entry is spoken from now on, once the user asks: its text may be about to change.
            if hasPlayed {
                playWhenReady = false
                load(change.entryID)
            } else {
                stop()
            }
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

        /// Once activation has finished, shows the player as paused if it failed.
        private func reconcile(_ activation: Task<Bool, Never>) {
            let started = generation
            Task { [weak self] in
                let activated = await activation.value
                self?.reconcileAfterActivation(activated: activated, generation: started)
            }
        }

        /// Playback starts before session activation finishes (to keep the tap instant). Once it has:
        /// on failure, show the player as paused; on success, restart the player if a deactivation
        /// that was already in flight stopped it in the meantime.
        private func reconcileAfterActivation(activated: Bool, generation started: Int) {
            guard started == generation, playWhenReady else { return }
            if !activated {
                pause()
            } else if let player, player.rate == 0 {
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
        refreshCommandAvailability()
        guard mediaSession != nil else { return }
        updateNowPlayingContent()
        updateNowPlayingSnapshot()
    }

    /// Whether Next and Previous can do anything: an entry with audio after or before this one, which sync,
    /// generation, import, deletion and reordering change without the session playing or pausing.
    private func refreshCommandAvailability() {
        let canSeek = liveSpeech == nil && player != nil
        if nowPlaying.canSeek != canSeek { nowPlaying.canSeek = canSeek }
        let (canGoPrevious, canGoNext) = neighbours
        // Assigned only on a change: the system is told again of every one.
        if nowPlaying.canGoNext != canGoNext { nowPlaying.canGoNext = canGoNext }
        if nowPlaying.canGoPrevious != canGoPrevious { nowPlaying.canGoPrevious = canGoPrevious }
    }

    var preparingSpeech: Bool { liveSpeech != nil && state == .preparing && playWhenReady }

    private func updateNowPlayingContent() {
        guard let entry else { return }
        let author = entry.folder?.name ?? "Koro"
        let status = preparingSpeech ? "Preparing speech…" : waitingStatus?.text
        let content = PublishedContent(
            id: entry.id,
            title: entry.title,
            authorName: status.map { "\($0) · \(author)" } ?? author,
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
        // A waiting session wants to play but has nothing to: the Lock Screen shows it paused.
        let playing = playWhenReady && state != .waiting && !preparingSpeech
        publishedPlayback = (currentTime, now, playing ? Double(rate) : 0)
        nowPlaying.playbackSnapshot = MediaPlaybackSnapshot(
            state: playing ? .playing(rate: rate) : .paused,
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

// MARK: - Support

/// The dates of an entry's position, which change when another device's or a backup's position is taken.
private struct PositionStamp: Equatable {
    var seconds: Date?
    var text: Date?
}

nonisolated extension Entry {
    fileprivate var positionStamp: PositionStamp {
        PositionStamp(seconds: lastPositionUpdatedAt, text: textOffsetUpdatedAt)
    }
}

/// The decoded current word timings and the text projection of one entry. Saving the position needs them every few
/// seconds, and decoding an hour of timings takes far longer than the save should.
///
/// A copy is valid for the entry's current audio, timings, timings' text identity and body; any change decodes
/// again. Timings of another text identity decode to nothing: they count as absent.
private final class TimingsCache {
    private(set) var decodeCount = 0
    private var entryID: UUID?
    private var revision = 0
    private var tokens: Data?
    private var current = false
    private var decoded: [WordToken] = []
    private struct TextKey: Equatable {
        var entryID: UUID
        var identity: TextIdentity
    }
    private var projectedKey: TextKey?
    private var projected = TextProjection.emptyProjection

    func words(of entry: Entry) -> [WordToken] {
        let revision = AudioLibrary.revision(of: entry.id)
        let current = entry.timingsAreCurrent
        if entryID == entry.id, self.revision == revision, tokens == entry.tokens, self.current == current {
            return decoded
        }
        entryID = entry.id
        self.revision = revision
        tokens = entry.tokens
        self.current = current
        decoded = []
        if current, let tokens {
            decodeCount += 1
            decoded = (try? JSONDecoder().decode([WordToken].self, from: tokens)) ?? []
        }
        return decoded
    }

    func text(of entry: Entry) -> TextProjection {
        // Keyed by the entry and the text's identity, not by the body string. Position code reads only the text and
        // its identity, which formatting does not change.
        let key = TextKey(entryID: entry.id, identity: entry.textIdentity)
        if projectedKey != key || projected.textHash != key.identity.hash {
            projectedKey = key
            projected = entry.projection
        }
        return projected
    }
}
