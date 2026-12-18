import Combine
import SwiftUI

/// What one reader shows: the entry's word timings and the word being spoken.
///
/// The player itself is `PlaybackSession`. When the session holds this reader's entry, its controls drive
/// the session; otherwise they show the saved position, and Play or a word tap moves the session here.
class PlaybackViewModel: ObservableObject {
    @Published var wordTokens: [WordToken] = []

    private let entry: Entry
    /// Captured up front: `entry` may be deleted by the time the reader is released.
    private let entryID: UUID
    private var session: PlaybackSession?

    init(entry: Entry) {
        self.entry = entry
        entryID = entry.id
    }

    isolated deinit {
        guard let session else { return }
        let id = entryID
        // Not during the view update that releases the reader.
        Task { @MainActor in session.readerClosed(id) }
    }

    /// Called when the reader appears, again each time it comes back.
    /// - Parameter restorePosition: start at the saved position; pass false when the caller positions
    ///   playback itself, such as when opening at a note.
    func attach(to session: PlaybackSession, restorePosition: Bool) {
        if self.session == nil {
            self.session = session
            session.readerOpened(entryID)
        }
        loadTokens()
        if entry.audioFileURL != nil {
            session.prepare(entryID, restorePosition: restorePosition)
        }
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

    var currentTime: TimeInterval {
        active?.currentTime ?? session?.cuedTime(for: entryID) ?? entry.startTime(words: wordTokens) ?? 0
    }
    var duration: TimeInterval? { active?.duration }
    var isPlaying: Bool { active?.playWhenReady ?? false }

    var activeRange: NSRange? {
        let time = currentTime
        if let active, active.isAtStart, !active.playWhenReady { return nil }
        if let token = wordTokens.first(where: { $0.startTime <= time && time < $0.endTime }) {
            return token.nsRange
        }
        // A saved pause can fall in silence between words.
        guard !isPlaying, time > 0 else { return nil }
        return wordTokens.last { $0.startTime <= time }?.nsRange
    }

    func togglePlayback() {
        if let active {
            active.togglePlayback()
        } else {
            session?.play(entryID)
        }
    }

    func skip(by seconds: TimeInterval) {
        if let active {
            active.skip(by: seconds)
        } else {
            session?.cue(entryID, at: max(0, currentTime + seconds))
        }
    }

    func seekToWord(at nsRange: NSRange) {
        guard let token = token(in: nsRange) else { return }
        session?.play(entryID, at: token.startTime)
    }

    /// Whether `nsRange` covers at least one spoken word (a quote of only punctuation doesn't).
    func canSeek(to nsRange: NSRange) -> Bool {
        entry.audioFileURL != nil && token(in: nsRange) != nil
    }

    /// Positions playback at the first word of `nsRange` without starting it. While the session holds
    /// another entry, the place is kept for the next Play here.
    func show(_ nsRange: NSRange) {
        guard let token = token(in: nsRange) else { return }
        if let active {
            active.seek(to: token.startTime)
        } else {
            session?.cue(entryID, at: token.startTime)
        }
    }

    private func token(in nsRange: NSRange) -> WordToken? {
        wordTokens.first { NSIntersectionRange($0.nsRange, nsRange).length > 0 }
    }
}
