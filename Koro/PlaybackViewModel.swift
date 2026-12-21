import BookImport
import Observation
import SwiftUI

/// What one reader shows: the entry's word timings and the word being spoken.
///
/// The player itself is `PlaybackSession`. When the session holds this reader's entry, its controls drive
/// the session; otherwise they show the saved position, and Play or a word tap moves the session here.
///
/// A reader of one entry registers it with the session (`register`) and prepares it (`prepare`); `attach` does both.
/// The continuous reader of a book keeps one model for its current chapter and one for the session's chapter, which
/// only supplies timings (`bind`): registering and preparing are separate steps there.
@Observable
final class PlaybackViewModel {
    var wordTokens: [WordToken] = []

    @ObservationIgnored private let entry: Entry
    /// Captured up front: `entry` may be deleted by the time the reader is released.
    @ObservationIgnored let entryID: UUID
    @ObservationIgnored private var session: PlaybackSession?
    /// The session was told that a reader of this entry is open, and not yet that it is closed.
    @ObservationIgnored private var isRegistered = false

    /// A manual seek supersedes the reader's opening position until Play or another navigation.
    private enum PendingStart { case chapterStart, manualSeek }
    private var pendingStart: PendingStart?
    var startsAtBeginning: Bool { pendingStart == .chapterStart }

    init(entry: Entry, startsAtBeginning: Bool = false) {
        pendingStart = startsAtBeginning ? .chapterStart : nil
        self.entry = entry
        entryID = entry.id
    }

    isolated deinit {
        guard let session, isRegistered else { return }
        let id = entryID
        // Not during the view update that releases the reader.
        Task { @MainActor in session.readerClosed(id) }
    }

    /// Reads the session without telling it that a reader is open: for a chapter that only supplies timings.
    func bind(to session: PlaybackSession) {
        if self.session == nil { self.session = session }
        loadTokens()
    }

    /// A reader of this entry is open. Safe to repeat.
    func register(on session: PlaybackSession) {
        bind(to: session)
        guard !isRegistered else { return }
        isRegistered = true
        session.readerOpened(entryID)
    }

    /// The reader of this entry went away, now rather than when the model is released. Safe to repeat.
    func close() {
        guard isRegistered, let session else { return }
        isRegistered = false
        session.readerClosed(entryID)
    }

    /// Start the display and relative skips at zero without loading audio or moving the session.
    private func previewChapterStart() {
        if !isPlaying { pendingStart = .chapterStart }
    }

    func prepareChapter(restorePosition: Bool) {
        if !restorePosition { previewChapterStart() }
        prepare(restorePosition: restorePosition)
    }

    /// Loads the entry's audio, paused, for a reader that opened on it. Does nothing without audio.
    private func prepare(restorePosition: Bool) {
        guard let session, entry.audioFileURL != nil else { return }
        session.prepare(entryID, restorePosition: restorePosition)
    }

    /// Called when the reader appears, again each time it comes back.
    /// - Parameter restorePosition: start at the saved position; pass false when the caller positions
    ///   playback itself, such as when opening at a note.
    func attach(to session: PlaybackSession, restorePosition: Bool) {
        register(on: session)
        // An already playing chapter may be paused remotely before the view observes a change.
        if isPlaying { clearPendingStart() }
        prepare(restorePosition: restorePosition)
    }

    func loadTokens() {
        // Timings made for another text count as absent: highlighting is off until current ones arrive.
        guard entry.timingsAreCurrent, let data = entry.tokens else {
            wordTokens = []
            return
        }
        do {
            wordTokens = try JSONDecoder().decode([WordToken].self, from: data)
        } catch {
            wordTokens = []
            print("❌ ReaderView: Failed to decode tokens: \(error)")
        }
    }

    /// The session, when it holds this reader's entry.
    private var active: PlaybackSession? {
        session?.entryID == entryID ? session : nil
    }

    /// What the entry's timings are now, to notice that they changed: their hash and whether they fit the text.
    var timingsStamp: String { "\(entry.tokensHash) \(entry.timingsAreCurrent)" }

    /// Whether the session holds this entry.
    var isActive: Bool { active != nil }

    var currentTime: TimeInterval {
        if startsAtBeginning && !isPlaying { return 0 }
        return active?.currentTime ?? session?.cuedTime(for: entryID) ?? entry.startTime(words: wordTokens) ?? 0
    }
    var duration: TimeInterval? { active?.duration }
    var isPlaying: Bool { active?.playWhenReady ?? false }

    var speechProgress: Double? {
        guard let speech = active?.liveSpeech else { return nil }
        if startsAtBeginning && !isPlaying { return 0 }
        return Double(speech.offset) / Double(speech.length)
    }

    func seekProgress(to fraction: Double) {
        guard let active else { return }
        if let speech = active.liveSpeech {
            pendingStart = isPlaying ? nil : .manualSeek
            active.seekSpeech(to: Int(fraction * Double(speech.length)))
        } else if let duration, duration > 0 {
            seek(to: fraction * duration)
        }
    }

    var activeRange: NSRange? {
        if let speech = active?.liveSpeech { return speech.activeRange }
        let time = currentTime
        if let active, active.isAtStart, !active.playWhenReady { return nil }
        if let token = wordTokens.first(where: { $0.startTime <= time && time < $0.endTime }) {
            return token.nsRange
        }
        // A saved pause can fall in silence between words.
        guard !isPlaying, time > 0 else { return nil }
        return wordTokens.last { $0.startTime <= time }?.nsRange
    }

    func clearPendingStart() {
        pendingStart = nil
    }

    func togglePlayback(startingAt shownOffset: Int? = nil) {
        if !isPlaying, pendingStart != .manualSeek, let offset = shownOffset ?? (startsAtBeginning ? 0 : nil) {
            play(fromTextOffset: offset)
            return
        }
        clearPendingStart()
        if let active {
            active.togglePlayback()
        } else {
            session?.play(entryID)
        }
    }

    /// Plays from the visible place in the text. The start of a chapter includes the pause before the first word.
    func play(fromTextOffset offset: Int) {
        clearPendingStart()
        if entry.folder?.kind == .book, entry.audioSource == .book, AudioLibrary.existingFile(for: entry) == nil {
            session?.play(entryID, fromTextOffset: offset)
        } else if let time = ReadingPosition.resumeTime(
            of: offset, in: wordTokens, includeLeadIn: entry.folder?.kind == .book)
        {
            session?.play(entryID, at: time)
        } else if offset == 0, entry.folder?.kind == .book, entry.audioFileURL != nil {
            // The start of the text is the start of the audio, with or without timings; the chapter's saved
            // position is not where it starts.
            session?.play(entryID, at: 0)
        } else if let active, active.state != .waiting {
            active.play()
        } else if entry.audioFileURL == nil {
            // No audio yet: the session waits for it with this place, and starts there when it arrives.
            session?.play(entryID, fromTextOffset: offset)
        } else {
            session?.play(entryID, at: 0)
        }
    }

    func skip(by seconds: TimeInterval) {
        let fromStart = startsAtBeginning && !isPlaying
        let target = max(0, currentTime + seconds)
        pendingStart = isPlaying ? nil : .manualSeek
        if let active, fromStart {
            active.skipFromStart(by: seconds)
        } else if let active {
            active.skip(by: seconds)
        } else {
            session?.cue(entryID, at: target)
        }
    }

    private var speaksText: Bool {
        entry.folder?.kind == .book && entry.folder?.speechSettings != nil && entry.audioSource == .book
            && AudioLibrary.existingFile(for: entry) == nil
    }

    func seekToWord(at nsRange: NSRange) {
        if speaksText {
            clearPendingStart()
            session?.play(entryID, fromTextOffset: nsRange.location, tappedWord: true)
            return
        }
        guard let token = token(in: nsRange) else { return }
        clearPendingStart()
        session?.play(entryID, at: token.startTime)
    }

    /// Whether `nsRange` covers at least one spoken word (a quote of only punctuation doesn't).
    func canSeek(to nsRange: NSRange) -> Bool {
        if speaksText {
            let text = entry.projection.text
            guard let range = Range(nsRange, in: text) else { return false }
            return text[range].contains { $0.isLetter || $0.isNumber }
        }
        return entry.audioFileURL != nil && token(in: nsRange) != nil
    }

    /// Positions playback at the first word of `nsRange` without starting it. While the session holds
    /// another entry, the place is kept for the next Play here.
    func show(_ nsRange: NSRange) {
        guard let token = token(in: nsRange) else { return }
        seek(to: token.startTime)
    }

    func seek(to time: TimeInterval) {
        pendingStart = isPlaying ? nil : .manualSeek
        if let active {
            active.seek(to: time)
        } else {
            session?.cue(entryID, at: time)
        }
    }

    private func token(in nsRange: NSRange) -> WordToken? {
        wordTokens.first { NSIntersectionRange($0.nsRange, nsRange).length > 0 }
    }
}
