import Foundation
import KoroLibrary

/// What choosing the next entry to play needs to know about an entry. A small value, so the choice is a pure
/// function that does not depend on SwiftData.
nonisolated struct PlaybackCandidate: Orderable {
    var id: UUID
    var createdAt: Date
    var sortOrder: Int
    /// The entry's audio can be played: it has a file that exists. Asked only of the entries the choice comes to: it
    /// looks at the disk, and a book can have thousands of chapters.
    let hasAudio: () -> Bool
    /// False for an auxiliary chapter of a book (EPUB `linear="no"`); every other entry is primary.
    var isPrimary: Bool
    /// False for a chapter known to have no text, such as a page with only a picture: there is nothing to speak.
    var hasText: Bool

    init(
        id: UUID, createdAt: Date, sortOrder: Int, hasAudio: @escaping @autoclosure () -> Bool, isPrimary: Bool = true,
        hasText: Bool = true
    ) {
        self.id = id
        self.createdAt = createdAt
        self.sortOrder = sortOrder
        self.hasAudio = hasAudio
        self.isPrimary = isPrimary
        self.hasText = hasText
    }

    /// Whether continuous playback of a book stops at this chapter.
    var isPlayedInBook: Bool { isPrimary && hasText }
}

nonisolated enum PlaybackPolicy {
    /// Skips entries without audio.
    case collection
    /// Waits for entries without audio and skips auxiliary chapters and chapters without text.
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
            return following.first { $0.hasAudio() }.map { .play($0.id) } ?? .none
        case .book:
            guard let next = following.first(where: \.isPlayedInBook) else { return .none }
            return next.hasAudio() ? .play(next.id) : .wait(for: next.id)
        }
    }

    /// Whether `choose` finds an entry in each direction, in one pass without sorting. A book waits for a chapter
    /// without audio, so its files are not looked at.
    static func directions(
        from candidates: [PlaybackCandidate], around current: UUID, policy: PlaybackPolicy
    ) -> (backward: Bool, forward: Bool) {
        guard let origin = candidates.first(where: { $0.id == current }) else { return (false, false) }
        var backward = false
        var forward = false
        for candidate in candidates where candidate.id != current {
            let isAfter = origin.precedes(candidate)
            if isAfter ? forward : backward { continue }
            guard policy == .book ? candidate.isPlayedInBook : candidate.hasAudio() else { continue }
            if isAfter { forward = true } else { backward = true }
            if backward && forward { break }
        }
        return (backward, forward)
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

}
