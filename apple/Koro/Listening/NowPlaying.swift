import KoroBindings
import NowPlaying
import SwiftUI

/// What the lock screen, the Control Center, the menu bar of the Mac and headphones show and control. A `MediaSession` observes it
/// and tells the system of each change.
@Observable
final class NowPlayingSurface: @MainActor MediaSessionRepresentable {
    let id = UUID().uuidString
    fileprivate(set) var content: (any MediaContentRepresentable)?
    fileprivate(set) var playbackSnapshot: MediaPlaybackSnapshot?
    fileprivate(set) var offer = Offer()
    @ObservationIgnored fileprivate(set) var entry: String?
    @ObservationIgnored fileprivate(set) var isWanted = false
    @ObservationIgnored fileprivate(set) var press: (PlayerButton) -> Void = { _ in }

    /// What can be done now. The rest is there, but disabled.
    struct Offer: Equatable {
        var canSeek = false
        var canSkip = false
        var canGoNext = false
        var canGoPrevious = false
    }

    var commands: [MediaCommand] {
        [
            .play { [weak self] in self?.press(.play) },
            .pause { [weak self] in self?.press(.pause) },
            .togglePlayPause { [weak self] in self?.toggle() },
            .skipForward(preferredIntervals: [10]) { [weak self] in self?.press(.skip($0)) }.enabled(offer.canSkip),
            .skipBackward(preferredIntervals: [10]) { [weak self] in self?.press(.skip(-$0)) }.enabled(offer.canSkip),
            .next { [weak self] in self?.press(.next) }.enabled(offer.canGoNext),
            .previous { [weak self] in self?.press(.previous) }.enabled(offer.canGoPrevious),
            .seekToPosition { [weak self] in self?.seek(to: $0) }.enabled(offer.canSeek),
        ]
    }

    /// The one button of headphones. It is Pause also while speech is prepared.
    func toggle() { press(isWanted ? .pause : .play) }

    func seek(to seconds: Double) { if let entry { press(.seek(entry: entry, to: .seconds(seconds))) } }
}

/// The place where the system shows one app of all that play.
protocol LockScreen: AnyObject {
    func claim(_ surface: NowPlayingSurface)
    /// When another app got it while this one was in the background, where the system ignores the claim.
    func reclaimIfLost(_ surface: NowPlayingSurface)
    func resign()
}

/// Decides what of the player reaches the system, and when: only what changed, and the time only when it strays from what the system
/// counts by itself.
final class NowPlayingPublisher {
    /// Plain values: the system can ask for the artwork when the entry is gone.
    private struct Content: Equatable {
        var entry: String
        var title: String
        var folder: String
        var duration: Double?
        var cover: String?
        var symbol: String
    }

    let surface = NowPlayingSurface()
    /// A button of the system.
    var press: (PlayerButton) -> Void {
        get { surface.press }
        set { surface.press = newValue }
    }

    /// None in the tests: the surface is kept as for the system.
    private let screen: (any LockScreen)?
    private var shown: PlayerShown?
    private var content: Content?
    private var state: MediaPlaybackSnapshot.PlaybackState?
    /// What the system was told last. Speech has no time.
    private var time: (seconds: Double, date: Date, rate: Double)?

    init(_ screen: (any LockScreen)? = nil) { self.screen = screen }

    func show(_ shown: PlayerShown, folder: Folder?, at now: Date = .now) {
        guard shown.isOffered, let entry = shown.entry else { return resign() }
        let claims = self.shown == nil || shown.isWanted && !surface.isWanted
        self.shown = shown
        (surface.entry, surface.isWanted) = (entry, shown.isWanted)
        let offer = NowPlayingSurface.Offer(
            canSeek: shown.canSeek, canSkip: shown.canSkip, canGoNext: shown.canGoNext, canGoPrevious: shown.canGoPrevious)
        // Set only when it changed: the system is told of each time.
        if surface.offer != offer { surface.offer = offer }
        publish(shown, entry, folder)
        publish(shown, at: now)
        if claims { screen?.claim(surface) }
    }

    /// Its folder can have another name or cover.
    func foldersChanged(_ find: (String?) -> Folder?) {
        if let shown, let entry = shown.entry { publish(shown, entry, find(shown.folder)) }
    }

    func cameToFront() { if surface.isWanted { screen?.reclaimIfLost(surface) } }

    private func resign() {
        guard shown != nil else { return }
        (shown, content, state, time) = (nil, nil, nil, nil)
        (surface.entry, surface.isWanted, surface.content, surface.playbackSnapshot) = (nil, false, nil, nil)
        surface.offer = .init()
        screen?.resign()
    }

    private func publish(_ shown: PlayerShown, _ entry: String, _ folder: Folder?) {
        let held = PlayerModel.Held(shown)
        let reason = held.preparesSpeech ? "Preparing speech…" : held.notice?.text
        let new = Content(
            entry: entry, title: shown.title, folder: [reason, folder?.name ?? "Koro"].compactMap(\.self).joined(separator: " · "),
            duration: shown.canSeek ? shown.duration : nil, cover: folder?.cover, symbol: folder?.symbol ?? "doc.text")
        guard new != content else { return }
        content = new
        surface.content = BookContent(
            id: entry, title: new.title, authorName: new.folder, duration: new.duration.map(MediaDuration.finite),
            artwork: Self.artwork(title: new.title, cover: new.cover, symbol: new.symbol))
    }

    private func publish(_ shown: PlayerShown, at now: Date) {
        let state: MediaPlaybackSnapshot.PlaybackState =
            switch shown.state {
            case .playing: .playing(rate: Float(shown.rate))
            // The time stands, and the button is Pause.
            case .preparing: .buffering
            default: .paused
            }
        let seconds = shown.canSeek ? shown.seconds : nil
        guard state != self.state || strays(seconds, at: now) else { return }
        self.state = state
        time = seconds.map { ($0, now, shown.state == .playing ? shown.rate : 0) }
        surface.playbackSnapshot = MediaPlaybackSnapshot(state: state, elapsedTime: seconds, timestamp: now)
    }

    /// As after a seek, or when the sound had to wait.
    private func strays(_ seconds: Double?, at now: Date) -> Bool {
        guard let seconds, let time else { return (seconds == nil) != (time == nil) }
        return abs(time.seconds + now.timeIntervalSince(time.date) * time.rate - seconds) > 0.5
    }

    private static func artwork(title: String, cover: String?, symbol: String) -> Artwork {
        // The system asks again when the ID is another one.
        Artwork(id: "\(cover ?? "drawn")|\(symbol)|\(title)") { size in
            guard let image = await image(title: title, cover: cover, symbol: symbol, side: max(size.width, size.height, 1)) else {
                throw ArtworkRepresentation.ArtworkRepresentationError.noRepresentationAvailable
            }
            return try ArtworkRepresentation(cgImage: image)
        }
    }

    /// The cover, or what the library draws where there is none. The system makes the corners round.
    static func image(title: String, cover: String?, symbol: String, side: CGFloat) async -> CGImage? {
        if let cover, let image = try? await blocking({ Images.load(URL(filePath: cover), side: side) }) { return image }
        let renderer = ImageRenderer(content: DrawnCover(title: title, symbol: symbol, size: side))
        renderer.scale = 1
        return renderer.cgImage
    }
}

final class SystemLockScreen: LockScreen {
    private var session: MediaSession<NowPlayingSurface>?

    func claim(_ surface: NowPlayingSurface) {
        let session = session ?? MediaSession(surface)
        self.session = session
        Task {
            // It was let go meanwhile.
            guard self.session === session else { return }
            do { try await session.requestToBecomeApplicationPrimary() } catch {
                logger.error("Now Playing: not the session of the app: \(error, privacy: .public)")
            }
            #if os(iOS)
                guard self.session === session else { return }
                // From the background it does nothing, as after a call, so the one before is always needed.
                do { try await session.requestToBecomeSystemPrimary() } catch {
                    logger.error("Now Playing: the lock screen was not taken: \(error, privacy: .public)")
                }
            #endif
        }
    }

    func reclaimIfLost(_ surface: NowPlayingSurface) {
        #if os(iOS)
            if let session, !session.isSystemPrimary { claim(surface) }
        #endif
    }

    func resign() { session = nil }
}
