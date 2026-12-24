import Foundation

/// When the next automatic sync is due. Only times: what happens is told to it, and it starts nothing.
public nonisolated struct SyncSchedule: Sendable {
    public struct Timing: Sendable {
        /// After the last change here, so that a series of them goes as one.
        var quiet: Duration = .seconds(15)
        /// After the first change that is not published, when they do not stop: playback saves its place all the time.
        var longest: Duration = .seconds(300)
        /// After another device's change was seen: its files arrive one by one.
        var settling: Duration = .seconds(5)
        /// After a run that did not bring everything. Doubled each time, up to `longestRetry`.
        var retry: Duration = .seconds(60)
        var longestRetry: Duration = .seconds(900)
        /// Between looks at the folder, since the system does not tell of every change. A look reads no contents.
        var interval: Duration = .seconds(60)

        public init() {}
    }

    enum End {
        case complete
        /// Files are still on their way.
        case incomplete
        case failed
        /// The user stopped it, or the system took the time away.
        case stopped
    }

    typealias Instant = ContinuousClock.Instant

    var timing = Timing()
    private var firstChange: Instant?
    private var lastChange: Instant?
    private var requested: Instant?
    private var retryAt: Instant?
    private var retries = 0
    /// The last run was stopped, and what it left waits for the next reason to sync.
    private(set) var isUnfinished = false

    init(timing: Timing = Timing()) { self.timing = timing }

    /// The run that is on began with changes here, or the last one did not publish: it can have saved changes made
    /// meanwhile together with its own.
    private var hasUnpublished = false

    /// Whether something here may not be published.
    var hasChanges: Bool { firstChange != nil || hasUnpublished }

    var due: Instant? {
        var times = [requested, retryAt].compactMap { $0 }
        if let firstChange, let lastChange {
            times.append(min(lastChange + timing.quiet, firstChange + timing.longest))
        }
        return times.min()
    }

    mutating func libraryChanged(at now: Instant) {
        if firstChange == nil { firstChange = now }
        lastChange = now
    }

    /// Another device published something.
    mutating func folderChanged(at now: Instant) { request(at: now + timing.settling) }

    mutating func request(at time: Instant) { requested = min(requested ?? time, time) }

    /// The user is back: what the last run left is taken now, not when its turn comes.
    mutating func resume(at now: Instant) {
        guard isUnfinished || retryAt != nil else { return }
        retries = 0
        request(at: now)
    }

    /// A sync takes everything there is now.
    mutating func began() {
        hasUnpublished = hasChanges
        (firstChange, lastChange, requested, retryAt) = (nil, nil, nil, nil)
        isUnfinished = false
    }

    mutating func ended(_ end: End, at now: Instant) {
        switch end {
        case .complete:
            hasUnpublished = false
            retries = 0
        case .incomplete, .failed:
            hasUnpublished = end == .failed
            let factor = 1 << min(retries, 10)
            retryAt = now + min(timing.retry * factor, timing.longestRetry)
            retries += 1
        case .stopped:
            isUnfinished = true
            hasUnpublished = true
        }
    }
}
