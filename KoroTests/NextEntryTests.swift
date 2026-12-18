import Foundation
import Testing

@testable import Koro

@Suite struct NextEntryTests {
    private func candidate(
        _ name: Int, order: Int, created: TimeInterval = 0, audio: Bool = true, primary: Bool = true
    ) -> PlaybackCandidate {
        PlaybackCandidate(
            id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", name))!,
            createdAt: Date(timeIntervalSince1970: created), sortOrder: order, hasAudio: audio, isPrimary: primary)
    }

    private func id(_ name: Int) -> UUID { candidate(name, order: 0).id }

    @Test func equalSortOrderFallsBackToCreationDateThenID() {
        // Handed over in no order: by date 3, 1, then 2 and 4 by id, since they share the order and the date.
        let entries = [
            candidate(4, order: 0, created: 20), candidate(1, order: 0, created: 10),
            candidate(3, order: 0, created: 5), candidate(2, order: 0, created: 20),
        ]

        #expect(NextEntry.choose(from: entries, after: id(3), policy: .collection) == .play(id(1)))
        #expect(NextEntry.choose(from: entries, after: id(1), policy: .collection) == .play(id(2)))
        #expect(NextEntry.choose(from: entries, after: id(2), policy: .collection) == .play(id(4)))
        #expect(
            NextEntry.choose(from: entries, after: id(4), direction: .backward, policy: .collection) == .play(id(2)))
    }

    @Test func orderIsTheSameAsTheListsOrder() {
        let entries = [candidate(1, order: 2), candidate(2, order: 0), candidate(3, order: 1)]

        let listed = entries.inLibraryOrder().map(\.id)
        var played = [listed[0]]
        while case .play(let next) = NextEntry.choose(from: entries, after: played.last!, policy: .collection) {
            played.append(next)
        }

        #expect(played == listed)
    }

    @Test func collectionSkipsEntriesWithoutAudio() {
        let entries = [
            candidate(1, order: 0), candidate(2, order: 1, audio: false), candidate(3, order: 2, audio: false),
            candidate(4, order: 3),
        ]

        #expect(NextEntry.choose(from: entries, after: id(1), policy: .collection) == .play(id(4)))
        #expect(
            NextEntry.choose(from: entries, after: id(4), direction: .backward, policy: .collection) == .play(id(1)))
    }

    @Test func collectionIgnoresAuxiliaryFlag() {
        let entries = [candidate(1, order: 0), candidate(2, order: 1, primary: false)]

        #expect(NextEntry.choose(from: entries, after: id(1), policy: .collection) == .play(id(2)))
    }

    @Test func firstAndLastEntryHaveNothingBeyond() {
        let entries = [candidate(1, order: 0), candidate(2, order: 1)]

        #expect(NextEntry.choose(from: entries, after: id(2), policy: .collection) == .none)
        #expect(NextEntry.choose(from: entries, after: id(1), direction: .backward, policy: .collection) == .none)
        #expect(NextEntry.choose(from: entries, after: id(2), policy: .book) == .none)
    }

    @Test func collectionEndsWhenNothingAfterHasAudio() {
        let entries = [candidate(1, order: 0), candidate(2, order: 1, audio: false)]

        #expect(NextEntry.choose(from: entries, after: id(1), policy: .collection) == .none)
    }

    @Test func entryOutsideTheFolderHasNoNext() {
        let entries = [candidate(1, order: 0), candidate(2, order: 1)]

        #expect(NextEntry.choose(from: entries, after: id(9), policy: .collection) == .none)
    }

    /// The order is read at the decision, so a change made during playback applies to the next one.
    @Test func reorderingAfterAnEarlierDecisionChangesTheNext() {
        var entries = [candidate(1, order: 0), candidate(2, order: 1), candidate(3, order: 2)]
        #expect(NextEntry.choose(from: entries, after: id(1), policy: .collection) == .play(id(2)))

        entries[2].sortOrder = 0
        entries[0].sortOrder = 1
        entries[1].sortOrder = 2

        #expect(NextEntry.choose(from: entries, after: id(1), policy: .collection) == .play(id(2)))
        #expect(NextEntry.choose(from: entries, after: id(3), policy: .collection) == .play(id(1)))
    }

    @Test func bookWaitsForAnEntryWithoutAudio() {
        let entries = [candidate(1, order: 0), candidate(2, order: 1, audio: false), candidate(3, order: 2)]

        #expect(NextEntry.choose(from: entries, after: id(1), policy: .book) == .wait(for: id(2)))
        #expect(NextEntry.choose(from: entries, after: id(3), direction: .backward, policy: .book) == .wait(for: id(2)))
    }

    @Test func bookSkipsAuxiliaryChaptersInBothDirections() {
        let entries = [
            candidate(1, order: 0), candidate(2, order: 1, primary: false),
            candidate(3, order: 2, audio: false, primary: false),
            candidate(4, order: 3),
        ]

        #expect(NextEntry.choose(from: entries, after: id(1), policy: .book) == .play(id(4)))
        #expect(NextEntry.choose(from: entries, after: id(4), direction: .backward, policy: .book) == .play(id(1)))
    }

    @Test func bookContinuesFromAnAuxiliaryChapterTheUserChose() {
        let entries = [candidate(1, order: 0), candidate(2, order: 1, primary: false), candidate(3, order: 2)]

        #expect(NextEntry.choose(from: entries, after: id(2), policy: .book) == .play(id(3)))
        #expect(NextEntry.choose(from: entries, after: id(2), direction: .backward, policy: .book) == .play(id(1)))
    }

    @Test func bookEndsWhenOnlyAuxiliaryChaptersRemain() {
        let entries = [
            candidate(1, order: 0), candidate(2, order: 1, primary: false), candidate(3, order: 2, primary: false),
        ]

        #expect(NextEntry.choose(from: entries, after: id(1), policy: .book) == .none)
    }

    @Test func readingNeighboursIgnoreAudioAndSkipAuxiliaryChapters() {
        let entries = [
            candidate(1, order: 0, audio: true), candidate(2, order: 1, audio: false),
            candidate(3, order: 2, audio: false, primary: false), candidate(4, order: 3, audio: true),
        ]

        #expect(NextEntry.readingNeighbours(of: id(1), in: entries) == (nil, id(2)))
        #expect(NextEntry.readingNeighbours(of: id(2), in: entries) == (id(1), id(4)))
        #expect(NextEntry.readingNeighbours(of: id(4), in: entries) == (id(2), nil))
        #expect(NextEntry.readingNeighbours(of: id(9), in: entries) == (nil, nil))
    }
}
