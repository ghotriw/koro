import Foundation
import NowPlaying
import Observation

/// What the system's Now Playing surfaces (Lock Screen, Control Center, the Mac menu bar,
/// headphone buttons) show and control. `NowPlayingPublisher` sets `content` and
/// `playbackSnapshot` at playback events; a `MediaSession` observes them and keeps the system in sync.
@Observable
final class ReaderNowPlaying: @MainActor MediaSessionRepresentable {
    let id = UUID().uuidString
    var content: (any MediaContentRepresentable)?
    var playbackSnapshot: MediaPlaybackSnapshot?
    /// The folder has an entry after or before the playing one; the commands are offered but disabled otherwise.
    var canSeek = false
    var canGoNext = false
    var canGoPrevious = false

    @ObservationIgnored weak var owner: PlaybackSession?

    var commands: [MediaCommand] {
        [
            .play { [weak self] in self?.owner?.play() },
            .pause { [weak self] in self?.owner?.pause() },
            .togglePlayPause { [weak self] in self?.owner?.togglePlayback() },
            .skipForward(preferredIntervals: [10]) { [weak self] interval in self?.owner?.skip(by: interval) },
            .skipBackward(preferredIntervals: [10]) { [weak self] interval in self?.owner?.skip(by: -interval) },
            .next { [weak self] in self?.owner?.next() }.enabled(canGoNext),
            .previous { [weak self] in self?.owner?.previous() }.enabled(canGoPrevious),
            .seekToPosition { [weak self] time in self?.owner?.seek(to: time) }.enabled(canSeek),
        ]
    }
}
