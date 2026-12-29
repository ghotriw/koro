import Foundation
import KoroBindings
import NowPlaying
import Observation
import Testing

@testable import Koro

@MainActor private final class FakeScreen: LockScreen {
    var log: [String] = []
    func claim(_ surface: NowPlayingSurface) { log.append("claim") }
    func reclaimIfLost(_ surface: NowPlayingSurface) { log.append("reclaim") }
    func resign() { log.append("resign") }
}

@MainActor struct NowPlayingTests {
    private let screen = FakeScreen()
    private let publisher: NowPlayingPublisher
    private let start = Date(timeIntervalSinceReferenceDate: 1000)
    private var surface: NowPlayingSurface { publisher.surface }

    init() { publisher = NowPlayingPublisher(screen) }

    private func shown(_ state: PlayerState = .playing, at seconds: Double = 0, rate: Double = 1) -> PlayerShown {
        var shown = PlayerShown.sample("a", isWanted: state == .playing || state == .preparing)
        (shown.state, shown.title, shown.seconds, shown.rate) = (state, "Chapter", seconds, rate)
        return shown
    }

    private func speech(_ state: PlayerState) -> PlayerShown {
        var shown = shown(state, at: 7)
        shown.canSeek = false
        return shown
    }

    private func show(_ shown: PlayerShown, after seconds: Double = 0) {
        publisher.show(shown, folder: .sample("Emma"), at: start + seconds)
    }

    private var content: BookContent? { surface.content as? BookContent }

    @Test func nothingIsShownThatIsNotOffered() {
        var opened = shown(.paused)
        opened.isOffered = false
        show(opened)
        #expect(surface.content == nil && surface.playbackSnapshot == nil && screen.log.isEmpty)
    }

    @Test func everythingIsWithdrawnOnceThePlayerLetsTheEntryGo() {
        show(shown())
        #expect(content?.title == "Chapter" && content?.authorName == "Emma" && surface.playbackSnapshot != nil)
        var gone = shown(.idle)
        gone.isOffered = false
        show(gone)
        #expect(surface.content == nil && surface.playbackSnapshot == nil && surface.offer == .init())
        // The same entry is shown again.
        show(shown())
        #expect(surface.content != nil && surface.playbackSnapshot != nil)
        #expect(screen.log == ["claim", "resign", "claim"])
    }

    @Test func itTakesTheScreenWithEachPlayAndBackInFront() {
        show(shown())
        show(shown(at: 0.05), after: 0.05)
        show(shown(.paused))
        publisher.cameToFront()
        #expect(screen.log == ["claim"])
        show(shown(.preparing))
        show(shown())
        publisher.cameToFront()
        #expect(screen.log == ["claim", "claim", "reclaim"])
    }

    @Test func theSystemIsNotToldAgainOfWhatDidNotChange() {
        show(shown())
        #expect(!changes { surface.content } when: { show(shown(at: 0.1), after: 0.1) })
        #expect(!changes { surface.commands } when: { show(shown(at: 0.1), after: 0.1) })
        #expect(!changes { surface.playbackSnapshot } when: { show(shown(at: 0.1), after: 0.1) })
        var other = shown()
        (other.title, other.canGoPrevious) = ("Next chapter", true)
        #expect(changes { surface.content } when: { show(other) })
        other.canGoPrevious = false
        #expect(changes { surface.commands } when: { show(other) })
    }

    @Test func theTimeIsToldAgainOnlyWhenItStrays() {
        show(shown(at: 10, rate: 2))
        // Five seconds at double rate lead to 20.
        #expect(!tells(shown(at: 20.4, rate: 2), after: 5))
        #expect(tells(shown(at: 15, rate: 2), after: 5))
        // From then on that counts.
        #expect(!tells(shown(at: 25, rate: 2), after: 10))
        #expect(tells(shown(at: 25, rate: 1), after: 10))
        #expect(surface.playbackSnapshot == MediaPlaybackSnapshot(state: .playing(rate: 1), elapsedTime: 25, timestamp: start + 10))
    }

    @Test func aPauseStandsStill() {
        show(shown(.paused, at: 10, rate: 2))
        #expect(!tells(shown(.paused, at: 10, rate: 2), after: 60))
        #expect(tells(shown(.paused, at: 5, rate: 2), after: 61))
    }

    @Test func speechHasNoLengthAndSaysWhileItIsPrepared() {
        show(speech(.preparing))
        #expect(content?.authorName == "Preparing speech… · Emma" && content?.duration == nil)
        #expect(surface.playbackSnapshot == MediaPlaybackSnapshot(state: .buffering, timestamp: start))
        show(speech(.playing))
        #expect(content?.authorName == "Emma" && content?.duration == nil)
        #expect(!surface.offer.canSeek)
        #expect(!tells(speech(.playing), after: 60))
    }

    @Test func whatWaitsStandsAndSaysWhy() {
        show(speech(.waiting(.model)))
        #expect(content?.authorName == "The voice is not on this device yet · Emma")
        #expect(surface.playbackSnapshot == MediaPlaybackSnapshot(state: .paused, timestamp: start))
        show(shown(.preparing))
        #expect(content?.authorName == "Emma", "a file is there in a moment")
    }

    @Test func aFolderCanHaveAnotherNameAndCover() {
        publisher.foldersChanged { _ in .sample("Emma") }
        #expect(surface.content == nil)
        publisher.show(shown(), folder: nil)
        #expect(content?.authorName == "Koro")
        let drawn = content?.artwork?.id
        var folder = Folder.sample("Emma")
        folder.cover = "/cover.jpg"
        publisher.foldersChanged { $0 == "book" ? folder : nil }
        #expect(content?.authorName == "Emma" && content?.artwork?.id != drawn)
        #expect(!changes { surface.content } when: { publisher.foldersChanged { _ in folder } })
    }

    @Test func itsButtonsAreEventsOfTheSystem() async {
        let player = FakePlayer()
        let library = LibraryModel(FakeCore(), player: player, sound: FakeSound())
        player.calls.answer { [shown = shown()] _ in PlayerAnswer(commands: [], shown: shown, stores: false, wantsSpeech: false) }
        library.player.send(.cameToFront)
        await library.player.settle()
        let surface = library.nowPlaying.surface
        #expect(surface.content != nil)
        surface.toggle()
        surface.seek(to: 5)
        await library.player.settle()
        #expect(player.calls.asked.suffix(2) == [
            .button(from: .system, button: .pause), .button(from: .system, button: .seek(entry: "a", to: .seconds(5))),
        ])
        player.calls.answer { [shown = shown(.paused)] _ in PlayerAnswer(commands: [], shown: shown, stores: false, wantsSpeech: false) }
        library.player.send(.cameToFront)
        await library.player.settle()
        surface.toggle()
        await library.player.settle()
        #expect(player.calls.asked.last == .button(from: .system, button: .play))
    }

    @Test func artIsDrawnWhereThereIsNoCover() async {
        for cover in [nil, "/missing.jpg"] {
            let image = await NowPlayingPublisher.image(title: "05 - Emma", cover: cover, symbol: "book.fill", side: 300)
            #expect(image?.width == 300 && image?.height == 300)
        }
    }

    private func tells(_ shown: PlayerShown, after seconds: Double) -> Bool {
        changes { surface.playbackSnapshot } when: { show(shown, after: seconds) }
    }

    /// Whether `change` writes what `read` reads, also when it writes the same.
    private func changes(_ read: () -> some Any, when change: () -> Void) -> Bool {
        let changed = Flag()
        withObservationTracking { _ = read() } onChange: { changed.set(true) }
        change()
        return changed.isSet
    }
}
