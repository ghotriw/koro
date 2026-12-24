import Foundation
import Testing

@testable import Koro
@testable import KoroLibrary

nonisolated private let viewport = NSRange(location: 400, length: 200)

@Test(arguments: [
    // (reason, word, viewport, expected layout)
    (RevealReason.jump, NSRange(location: 500, length: 5), Optional(viewport), RevealLayout.prefix),
    (.jump, NSRange(location: 0, length: 5), NSRange(location: 0, length: 100), .prefix),
    // Inside the viewport: the word alone.
    (.follow, NSRange(location: 500, length: 5), viewport, .range(NSRange(location: 500, length: 5))),
    (.follow, NSRange(location: 400, length: 5), viewport, .range(NSRange(location: 400, length: 5))),
    (
        .follow, NSRange(location: 5, length: 3), NSRange(location: 0, length: 100),
        .range(NSRange(location: 5, length: 3))
    ),
    // Crossing the viewport's end: the word, which starts in laid-out text.
    (.follow, NSRange(location: 598, length: 5), viewport, .range(NSRange(location: 598, length: 5))),
    // After the viewport: the gap from its end through the word, up to one viewport length past it.
    (.follow, NSRange(location: 650, length: 5), viewport, .range(NSRange(location: 600, length: 55))),
    (.follow, NSRange(location: 800, length: 5), viewport, .range(NSRange(location: 600, length: 205))),
    (.follow, NSRange(location: 801, length: 5), viewport, .prefix),
    // Before the viewport: its place depends on text that is not laid out.
    (.follow, NSRange(location: 399, length: 5), viewport, .prefix),
    (.follow, NSRange(location: 200, length: 5), viewport, .prefix),
    // No usable viewport.
    (.follow, NSRange(location: 500, length: 5), NSRange(location: 400, length: 0), .prefix),
    (.follow, NSRange(location: 500, length: 5), nil, .prefix),
])
func followLaysOutOnlyWhatContinuesTheViewport(
    reason: RevealReason, word: NSRange, viewport: NSRange?, expected: RevealLayout
) {
    #expect(RevealReason.layout(reason: reason, word: word, viewport: viewport) == expected)
}

@Test(arguments: [
    (false, false, false, true, RevealReason.follow),
    (true, false, false, true, .jump),
    (false, true, false, true, .jump),
    (false, false, true, true, .jump),
    (false, false, false, false, .jump),
])
func onlyAMovedWordFollows(
    rebuilt: Bool, opening: Bool, navigatedToNote: Bool, activeWordMoved: Bool, expected: RevealReason
) {
    #expect(
        RevealReason.choose(
            rebuilt: rebuilt, opening: opening, navigatedToNote: navigatedToNote, activeWordMoved: activeWordMoved)
            == expected)
}
