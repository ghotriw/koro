import Foundation
import NowPlaying
import SwiftUI

/// Decides what of the player reaches the system's Now Playing surfaces and when: from the first Play until the player
/// lets its entry go, and only what changed. `PlaybackSession` says what it holds; nothing here changes the session.
final class NowPlayingPublisher {
    /// What is shown about the entry. Plain values: the system may ask for the artwork after the entry is gone.
    struct Content: Equatable {
        var id: UUID
        var title: String
        var authorName: String
        var duration: TimeInterval?
        /// The folder's cover image, if it has one; otherwise the artwork is drawn from the title.
        var coverImageName: String?
    }

    /// Where the player is. The system extrapolates the position from it, so it is published at playback events, not
    /// every tick.
    struct Playback: Equatable {
        var elapsed: TimeInterval
        var rate: Float
        var isPlaying: Bool
    }

    /// What the system reads, and the commands it offers.
    let surface = ReaderNowPlaying()
    /// Between `claim` and `resign`; nothing is published outside them.
    private(set) var isClaimed = false
    private let reachesSystem: Bool
    private var mediaSession: MediaSession<ReaderNowPlaying>?
    private var publishedContent: Content?
    /// The last published elapsed time, its timestamp and rate, to spot drift from the real player.
    private var published: (elapsed: TimeInterval, date: Date, rate: Double)?

    /// - Parameter reachesSystem: false in tests: `surface` is kept as for the system, which does not hear of it.
    init(reachesSystem: Bool) {
        self.reachesSystem = reachesSystem
    }

    /// Makes the session the app's primary one, so the Lock Screen, Control Center and headphone buttons
    /// show and drive it. On iOS, also takes the Lock Screen from other apps (the system ignores that while
    /// the app is in the background).
    func claim() {
        isClaimed = true
        guard reachesSystem else { return }
        let mediaSession = self.mediaSession ?? MediaSession(surface)
        self.mediaSession = mediaSession
        Task { [weak self] in
            // Withdrawn in the meantime.
            guard self?.mediaSession === mediaSession else { return }
            // Always become the app's primary session: the system-primary request below does nothing
            // in the background (e.g. resuming after an interruption), so it can't be relied on for it.
            do {
                try await mediaSession.requestToBecomeApplicationPrimary()
            } catch {
                print("❌ Now Playing: couldn't become application primary: \(error)")
            }
            #if os(iOS)
                do {
                    try await mediaSession.requestToBecomeSystemPrimary()
                } catch {
                    print("❌ Now Playing: couldn't become system primary: \(error)")
                }
            #endif
        }
    }

    #if os(iOS)
        /// Takes the Lock Screen back if it was lost while in the background, where the system-primary request has no
        /// effect.
        func reclaimIfLost() {
            guard let mediaSession, !mediaSession.isSystemPrimary else { return }
            claim()
        }
    #endif

    func resign() {
        isClaimed = false
        mediaSession = nil
        published = nil
        publishedContent = nil
        surface.content = nil
        surface.playbackSnapshot = nil
    }

    /// Offered also before the claim: the screens read them too.
    func offer(canSeek: Bool, canGoPrevious: Bool, canGoNext: Bool) {
        // Assigned only on a change: the system is told again of every one.
        if surface.canSeek != canSeek { surface.canSeek = canSeek }
        if surface.canGoNext != canGoNext { surface.canGoNext = canGoNext }
        if surface.canGoPrevious != canGoPrevious { surface.canGoPrevious = canGoPrevious }
    }

    func publish(_ content: Content) {
        // Reassigning unchanged content would make the session resend it.
        guard isClaimed, content != publishedContent || surface.content == nil else { return }
        publishedContent = content
        surface.content = BookContent(
            id: content.id.uuidString,
            title: content.title,
            authorName: content.authorName,
            duration: content.duration.map(MediaDuration.finite),
            artwork: Self.artwork(title: content.title, coverImageName: content.coverImageName)
        )
    }

    func publish(_ playback: Playback, at now: Date = .now) {
        guard isClaimed else { return }
        published = (playback.elapsed, now, playback.isPlaying ? Double(playback.rate) : 0)
        surface.playbackSnapshot = MediaPlaybackSnapshot(
            state: playback.isPlaying ? .playing(rate: playback.rate) : .paused,
            elapsedTime: playback.elapsed,
            timestamp: now
        )
    }

    /// Republishes the position if the player strayed from where the system extrapolates it
    /// (a stall, or a seek that landed elsewhere).
    func correctDrift(to playback: Playback, at now: Date = .now) {
        guard let published else { return }
        let expected = published.elapsed + now.timeIntervalSince(published.date) * published.rate
        if abs(expected - playback.elapsed) > 0.5 { publish(playback, at: now) }
    }

    /// The cover the library shows: the folder's image, or the title's gradient and initial.
    private static func artwork(title: String, coverImageName: String?) -> Artwork {
        // A new id makes the system ask again, so it must change whenever the picture does.
        Artwork(id: "\(coverImageName ?? "generated")|\(title)") { size in
            let image = await MainActor.run {
                let side = max(size.width, size.height, 1)
                let renderer = ImageRenderer(
                    content: CoverArtwork(
                        title: title, imageName: coverImageName, size: side, isFolder: false, iconName: nil
                    )
                )
                // Render the requested size as is; if it turns out to be in points, raise this to the display scale.
                renderer.scale = 1
                return renderer.cgImage
            }
            guard let image else { throw ArtworkRepresentation.ArtworkRepresentationError.noRepresentationAvailable }
            return try ArtworkRepresentation(cgImage: image)
        }
    }
}
