import Foundation
import KoroLibrary
import Observation

/// Playback in the continuous reader of a book (docs/books-continuous-reading.md, step 4). The session plays one
/// chapter at a time; the reader shows the whole book, so two chapters matter to it:
///
/// - the current chapter (decision 6) has the player: its controls, its cued position, its reader registration;
/// - the session's chapter supplies the word timings of the highlight.
///
/// They are two models of `PlaybackViewModel`, created when they are needed and dropped when they are not, and the
/// same one when the chapters are the same. Neither prepares the session: that happens when the reader opens and on
/// Play, never while the user scrolls past chapters.
@MainActor @Observable
final class BookPlayback {
    @ObservationIgnored private let session: PlaybackSession
    /// Whether the audio leads: the reader keeps the spoken word in sight (decision 8, `PlaybackFollowing`).
    private(set) var isFollowing: Bool

    /// The model of the current chapter, registered with the session as an open reader.
    private(set) var player: PlaybackViewModel?
    /// The model of the session's chapter while it is not the current one: timings only, not registered.
    private(set) var other: PlaybackViewModel?

    /// The chapters this reader has registered with the session as open, in the order it did.
    @ObservationIgnored private var registered: [UUID] = []

    /// The chapters of the book by id, in reading order.
    private let chapter: (UUID) -> Entry?

    init(session: PlaybackSession, following: Bool, chapter: @escaping (UUID) -> Entry?) {
        self.session = session
        isFollowing = following
        self.chapter = chapter
    }

    // MARK: - Chapters

    /// The current chapter is `entry`. Its registration with the session as an open reader is kept for as long as
    /// this reader is open (`close`): letting go of a chapter when the user scrolls on would erase its cued place and
    /// stop its preview, which a scroll must not do. Nothing is prepared.
    func show(_ entry: Entry) {
        guard player?.entryID != entry.id else {
            player?.loadTokens()
            return
        }
        let previous = player
        let model: PlaybackViewModel
        if let existing = other, existing.entryID == entry.id {
            model = existing
            other = nil
        } else {
            model = PlaybackViewModel(entry: entry)
            model.bind(to: session)
        }
        player = model
        if !registered.contains(entry.id) {
            registered.append(entry.id)
            session.readerOpened(entry.id)
        } else {
            session.readerShows(entry.id)
        }
        // The chapter just left may be the session's: it keeps supplying the highlight.
        if let previous, previous.entryID == session.entryID { other = previous }
        refreshSpoken()
    }

    /// The reader opened: loads the audio of the current chapter, paused, if it has a file. Never called by a scroll: a chapter that
    /// is only scrolled past is not loaded, and Play of one goes through `session.play`.
    /// - Parameter restorePosition: start at the chapter's saved position. Every entry does but a chapter chosen
    ///   from the contents, which starts at its beginning; a place named by a note never moves the audio.
    func prepareCurrent(restorePosition: Bool) {
        player?.prepareChapter(restorePosition: restorePosition)
    }

    /// The session moved: keeps a timings model for the session's chapter exactly while it holds a chapter of this
    /// book that is not the current one.
    func refreshSpoken() {
        guard let id = session.entryID, id != player?.entryID, let entry = chapter(id) else {
            other = nil
            return
        }
        guard other?.entryID != id else { return }
        let model = PlaybackViewModel(entry: entry)
        model.bind(to: session)
        other = model
    }

    /// The timings changed (alignment or generation of a chapter).
    func reloadTimings() {
        player?.loadTokens()
        other?.loadTokens()
    }

    /// Previous or Next in the player: the session moves and the reader follows it. A chapter being listened to asks
    /// first; the answer reaches `moved()`.
    /// - Returns: whether the session moved now.
    @discardableResult
    func move(_ direction: PlaybackDirection) -> Bool {
        guard session.requestMove(direction) else { return false }
        moved()
        return true
    }

    /// The session moved by the user's choice.
    func moved() {
        apply(.movedPlayer)
    }

    /// The model that has the timings of the session's chapter, if the session holds a chapter of this book.
    var spoken: PlaybackViewModel? {
        guard let id = session.entryID else { return nil }
        if player?.entryID == id { return player }
        return other?.entryID == id ? other : nil
    }

    /// The timings of `entry`, for a tap on a word of any chapter: the model that exists, or a short-lived one.
    func timings(for entry: Entry) -> PlaybackViewModel {
        if player?.entryID == entry.id { return player! }
        if other?.entryID == entry.id { return other! }
        let model = PlaybackViewModel(entry: entry)
        model.bind(to: session)
        return model
    }

    /// The reader goes away: every chapter it opened is closed at once.
    func close() {
        for id in Self.closingOrder(registered, sessionEntry: session.entryID) { session.readerClosed(id) }
        registered = []
        player = nil
        other = nil
    }

    /// The session's chapter goes last: closing it may hand the player to the reader below in the stack
    /// (`readerClosed` prepares `readers.last`), which must not be another chapter of this book about to close.
    nonisolated static func closingOrder(_ registered: [UUID], sessionEntry: UUID?) -> [UUID] {
        registered.filter { $0 != sessionEntry } + registered.filter { $0 == sessionEntry }
    }

    isolated deinit {
        guard !registered.isEmpty else { return }
        let session = session
        let ids = Self.closingOrder(registered, sessionEntry: session.entryID)
        // Not during the view update that releases the reader.
        Task { @MainActor in for id in ids { session.readerClosed(id) } }
    }

    // MARK: - Where the word is

    /// The word the session speaks (or rests at), in the book's offsets. Nil when the session holds nothing of this
    /// book, or no word is spoken yet.
    func spokenRange(in map: BookTextMap) -> NSRange? {
        guard let model = spoken, let word = model.activeRange else { return nil }
        return map.bookRange(chapter: model.entryID, range: word)
    }

    /// Where playback is, for going back to it: the spoken word, else the start of the session's chapter.
    func returnTarget(in map: BookTextMap) -> NSRange? {
        if let word = spokenRange(in: map) { return word }
        return session.entryID.flatMap { BookOpening.startRange(of: $0, in: map) }
    }

    /// Where the text goes when the paused audio moved: the word there, else its place in the text.
    func target(of move: PlaybackSession.PausedMove, in map: BookTextMap) -> NSRange? {
        if let word = spokenRange(in: map) { return word }
        guard let place = move.place, map.length > 0,
            let offset = map.bookOffset(chapter: place.chapter, offset: place.offset)
        else { return nil }
        return NSRange(location: min(offset, map.length - 1), length: 1)
    }

    /// The place of listening in the current chapter, in the chapter's own offsets: the word at its position.
    var listeningPlace: NSRange? { player?.activeRange }

    // MARK: - Following

    func apply(_ event: PlaybackFollowing.Event) {
        switch event {
        case .scrollStopped, .chosePlace: player?.clearPendingStart()
        case .startedPlaying, .movedPlayer: spoken?.clearPendingStart()
        case .tappedWord: break
        }
        isFollowing = PlaybackFollowing.after(event)
    }

    /// A tap on a word of `entry`: playback starts there and the reader follows. A book without a local
    /// recording can start speech directly from the tapped text.
    @discardableResult
    func tapWord(in entry: Entry, range: NSRange) -> Bool {
        let model = timings(for: entry)
        guard model.canSeek(to: range) else { return false }
        model.seekToWord(at: range)
        apply(.tappedWord)
        return true
    }

    /// The model the player bar controls: the session's chapter while the audio leads, wherever the user has scrolled,
    /// and the current chapter while the text leads.
    var controlled: PlaybackViewModel? { isFollowing ? spoken ?? player : player }

    /// Play or Pause in the player bar. Starting to play makes the reader follow.
    /// - Parameter shownOffset: the place the reader shows in the current chapter. A free reader starts playing
    ///   there; a following one continues the session at its exact seconds.
    func togglePlayback(startingAt shownOffset: Int? = nil) {
        guard let controlled else { return }
        let starts = !controlled.isPlaying
        controlled.togglePlayback(startingAt: isFollowing ? nil : shownOffset)
        if starts { apply(.startedPlaying) }
    }
}
