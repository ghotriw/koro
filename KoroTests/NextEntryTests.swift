import Foundation
import Testing

@testable import Koro
@testable import KoroLibrary

@Suite struct NextEntryTests {
    private func candidate(
        _ name: Int, order: Int, created: TimeInterval = 0, audio: Bool = true, primary: Bool = true,
        text: Bool = true
    ) -> PlaybackCandidate {
        PlaybackCandidate(
            id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", name))!,
            createdAt: Date(timeIntervalSince1970: created), sortOrder: order, hasAudio: audio, isPrimary: primary,
            hasText: text)
    }

    /// `directions` answers what `choose` would find, for every entry, policy and direction.
    @Test func theAvailableDirectionsAreTheOnesAChoiceFinds() {
        let entries = [
            candidate(4, order: 0, created: 20, audio: false), candidate(1, order: 0, created: 10, primary: false),
            candidate(3, order: 0, created: 5), candidate(2, order: 0, created: 20),
            candidate(5, order: 7, audio: false), candidate(6, order: 8, audio: false, text: false),
        ]
        for policy in [PlaybackPolicy.book, .collection] {
            for current in entries.map(\.id) + [id(9)] {
                let found = NextEntry.directions(from: entries, around: current, policy: policy)
                func chosen(_ direction: PlaybackDirection) -> Bool {
                    NextEntry.choose(from: entries, after: current, direction: direction, policy: policy) != .none
                }
                #expect(found.forward == chosen(.forward))
                #expect(found.backward == chosen(.backward))
            }
        }
    }

    @Test func aBookAsksForNoFileToTellWhetherItCanMoveAndForOneToMove() {
        var asked = 0
        func chapter(_ name: Int) -> PlaybackCandidate {
            func look() -> Bool {
                asked += 1
                return true
            }
            return PlaybackCandidate(id: id(name), createdAt: .distantPast, sortOrder: name, hasAudio: look())
        }
        let chapters = (1...50).map(chapter)
        #expect(NextEntry.directions(from: chapters, around: id(25), policy: .book) == (true, true))
        #expect(asked == 0)
        #expect(NextEntry.choose(from: chapters, after: id(25), policy: .book) == .play(id(26)))
        #expect(asked == 1)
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

    @Test func bookPassesOverChaptersWithoutText() {
        let entries = [
            candidate(1, order: 0, audio: false, text: false), candidate(2, order: 1),
            candidate(3, order: 2, audio: false, text: false), candidate(4, order: 3, audio: false),
            candidate(5, order: 4, audio: false, text: false),
        ]

        #expect(NextEntry.choose(from: entries, after: id(2), policy: .book) == .wait(for: id(4)))
        #expect(NextEntry.choose(from: entries, after: id(4), direction: .backward, policy: .book) == .play(id(2)))
        #expect(NextEntry.choose(from: entries, after: id(4), policy: .book) == .none)
        #expect(NextEntry.choose(from: entries, after: id(2), direction: .backward, policy: .book) == .none)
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

}
