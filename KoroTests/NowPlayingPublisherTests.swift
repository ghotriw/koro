import Foundation
import NowPlaying
import Testing

@testable import Koro
@testable import KoroLibrary

@MainActor
struct NowPlayingPublisherTests {
    private let publisher = NowPlayingPublisher(reachesSystem: false)
    private let start = Date(timeIntervalSinceReferenceDate: 1000)

    private func content(_ title: String = "Chapter") -> NowPlayingPublisher.Content {
        NowPlayingPublisher.Content(id: UUID(), title: title, authorName: "Book", duration: 60)
    }

    private func playing(at elapsed: TimeInterval, rate: Float = 1) -> NowPlayingPublisher.Playback {
        NowPlayingPublisher.Playback(elapsed: elapsed, rate: rate, isPlaying: true)
    }

    @Test func nothingIsShownBeforeTheFirstPlay() {
        publisher.publish(content())
        publisher.publish(playing(at: 5))
        publisher.correctDrift(to: playing(at: 50))

        #expect(publisher.surface.content == nil)
        #expect(publisher.surface.playbackSnapshot == nil)
    }

    @Test func everythingIsWithdrawnOnceThePlayerLetsTheEntryGo() {
        publisher.claim()
        let shown = content()
        publisher.publish(shown)
        publisher.publish(playing(at: 5))
        #expect(publisher.surface.content != nil)
        #expect(publisher.surface.playbackSnapshot != nil)

        publisher.resign()
        #expect(publisher.surface.content == nil)
        #expect(publisher.surface.playbackSnapshot == nil)

        // The same entry played again is shown again.
        publisher.claim()
        publisher.publish(shown)
        #expect(publisher.surface.content != nil)
    }

    @Test func theSystemIsNotToldAgainOfWhatDidNotChange() {
        publisher.claim()
        let shown = content()
        publisher.publish(shown)
        publisher.offer(canSeek: true, canGoPrevious: false, canGoNext: true)
        let surface = publisher.surface

        #expect(
            !changes {
                surface.content
            } when: {
                publisher.publish(shown)
            })
        #expect(
            changes {
                surface.content
            } when: {
                publisher.publish(content("Next chapter"))
            })
        #expect(
            !changes {
                surface.commands
            } when: {
                publisher.offer(canSeek: true, canGoPrevious: false, canGoNext: true)
            })
        #expect(
            changes {
                surface.commands
            } when: {
                publisher.offer(canSeek: true, canGoPrevious: true, canGoNext: true)
            })
    }

    @Test func thePositionIsPublishedAgainOnlyWhenThePlayerStrays() {
        publisher.claim()
        publisher.publish(playing(at: 10, rate: 2), at: start)

        // Five seconds at double rate lead to 20.
        #expect(!corrects(to: playing(at: 20.4, rate: 2), after: 5))
        #expect(corrects(to: playing(at: 15, rate: 2), after: 5))
        // From then on the corrected position counts.
        #expect(!corrects(to: playing(at: 25, rate: 2), after: 10))
    }

    @Test func aPausedPositionDoesNotRunOn() {
        publisher.claim()
        let paused = NowPlayingPublisher.Playback(elapsed: 10, rate: 2, isPlaying: false)
        publisher.publish(paused, at: start)

        #expect(!corrects(to: paused, after: 60))
    }

    private func corrects(to playback: NowPlayingPublisher.Playback, after seconds: TimeInterval) -> Bool {
        let surface = publisher.surface
        return changes {
            surface.playbackSnapshot
        } when: {
            publisher.correctDrift(to: playback, at: start + seconds)
        }
    }

    /// Whether `change` writes what `read` reads, also when it writes the same.
    private func changes(_ read: () -> some Any, when change: () -> Void) -> Bool {
        let changed = Flag()
        withObservationTracking {
            _ = read()
        } onChange: {
            changed.isSet = true
        }
        change()
        return changed.isSet
    }
}

private final class Flag: @unchecked Sendable {
    nonisolated(unsafe) var isSet = false
}
