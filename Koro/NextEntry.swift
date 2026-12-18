import Foundation

/// What choosing the next entry to play needs to know about an entry. A small value, so the choice is a pure
/// function that does not depend on SwiftData.
nonisolated struct PlaybackCandidate: Orderable, Equatable {
    var id: UUID
    var createdAt: Date
    var sortOrder: Int
    /// The entry's audio can be played: it has a file that exists.
    var hasAudio: Bool
    /// False for an auxiliary chapter of a book (EPUB `linear="no"`); every other entry is primary.
    var isPrimary = true
}

nonisolated enum PlaybackPolicy {
    /// Skips entries without audio.
    case collection
    /// Waits for entries without audio and skips auxiliary chapters.
    case book
}

nonisolated enum PlaybackDirection {
    case forward, backward
}

nonisolated enum NextEntry: Equatable {
    /// Play this entry.
    case play(UUID)
    /// A book's next entry has no audio yet: wait for it.
    case wait(for: UUID)
    /// The end of the folder in that direction.
    case none

    /// The entry that follows `current` in `direction`, in the shared order (`inLibraryOrder`). The order is read
    /// now; no queue is kept. An entry that is not among the candidates, such as one moved to another folder,
    /// has no next one.
    static func choose(
        from candidates: [PlaybackCandidate], after current: UUID, direction: PlaybackDirection = .forward,
        policy: PlaybackPolicy
    ) -> NextEntry {
        guard let (before, after) = around(current, in: candidates) else { return .none }
        let following: [PlaybackCandidate] = direction == .forward ? Array(after) : before.reversed()
        switch policy {
        case .collection:
            return following.first { $0.hasAudio }.map { .play($0.id) } ?? .none
        case .book:
            guard let next = following.first(where: \.isPrimary) else { return .none }
            return next.hasAudio ? .play(next.id) : .wait(for: next.id)
        }
    }

    /// The candidates before and after `current` in the shared order, sorted once. Nil when `current` is not among
    /// them. The one place that decides what comes before and after what.
    private static func around(
        _ current: UUID, in candidates: [PlaybackCandidate]
    ) -> (before: ArraySlice<PlaybackCandidate>, after: ArraySlice<PlaybackCandidate>)? {
        let ordered = candidates.inLibraryOrder()
        guard let index = ordered.firstIndex(where: { $0.id == current }) else { return nil }
        return (ordered[..<index], ordered[(index + 1)...])
    }

    /// The chapters the reader moves to from `current` in a book, by reading order alone: auxiliary chapters are
    /// skipped, audio does not matter. Nil at either end or when `current` is not among the candidates.
    static func readingNeighbours(of current: UUID, in candidates: [PlaybackCandidate]) -> (
        previous: UUID?, next: UUID?
    ) {
        guard let (before, after) = around(current, in: candidates) else { return (nil, nil) }
        return (before.last(where: \.isPrimary)?.id, after.first(where: \.isPrimary)?.id)
    }
}
