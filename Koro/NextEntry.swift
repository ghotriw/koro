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
        let ordered = candidates.inLibraryOrder()
        guard let index = ordered.firstIndex(where: { $0.id == current }) else { return .none }
        let following: [PlaybackCandidate] =
            direction == .forward ? Array(ordered[(index + 1)...]) : ordered[..<index].reversed()
        switch policy {
        case .collection:
            return following.first { $0.hasAudio }.map { .play($0.id) } ?? .none
        case .book:
            guard let next = following.first(where: \.isPrimary) else { return .none }
            return next.hasAudio ? .play(next.id) : .wait(for: next.id)
        }
    }
}
