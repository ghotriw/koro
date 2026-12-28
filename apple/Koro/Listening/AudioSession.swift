import AVFoundation
import KoroBindings

/// The app's hold on the sound of the device, and what the system says about it.
protocol SoundSession: AnyObject {
    var happened: (PlayerEvent) -> Void { get set }
    func activate(_ done: @escaping (Bool) -> Void)
    func deactivate()
}

#if os(iOS)
    /// The audio session of the app. Its calls block, so they are made away from the main thread, one after the other.
    final class AudioSession: SoundSession {
        var happened: (PlayerEvent) -> Void = { _ in }

        private var last: Task<Void, Never>?
        private var release: Task<Void, Never>?
        private var isWanted = false
        private var tokens: [NotificationCenter.ObservationToken] = []
        private var routes: (any NSObjectProtocol)?

        init() {
            let (center, session) = (NotificationCenter.default, AVAudioSession.sharedInstance())
            tokens = [
                center.addObserver(of: session, for: .didBecomeInactive) { [weak self] message in
                    // Else the app has let it go by itself.
                    guard case .systemInterruption(let context) = message.deactivationResult else { return }
                    self?.happened(Self.event(of: context.reason))
                },
                center.addObserver(of: session, for: .resumptionRecommendation) { [weak self] message in
                    self?.happened(.interruptionEnded(resumes: message.recommendation == .shouldResume))
                },
            ]
            routes = center.addObserver(
                forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
            ) { [weak self] notification in
                let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
                MainActor.assumeIsolated { self?.happened(.outputLost) }
            }
        }

        isolated deinit {
            tokens.forEach(NotificationCenter.default.removeObserver)
            if let routes { NotificationCenter.default.removeObserver(routes) }
        }

        /// The system also interrupts the app that is Now Playing when its headphones go, and that ends only by the user.
        static func event(of reason: AVAudioSession.InterruptionReason) -> PlayerEvent {
            reason == .routeDisconnected ? .outputLost : .interruptionBegan
        }

        /// Each time it plays: after an interruption the system may have taken it away.
        func activate(_ done: @escaping (Bool) -> Void) {
            isWanted = true
            release?.cancel()
            inOrder { done(await Self.activated()) }
        }

        @concurrent private nonisolated static func activated() async -> Bool {
            let session = AVAudioSession.sharedInstance()
            do {
                // It blocks.
                try session.setCategory(.playback, mode: .spokenAudio)
                return try await session.activate()
            } catch {
                logger.error("the audio session was not activated: \(error, privacy: .public)")
                return false
            }
        }

        /// A moment later, so that it is not let go between two chapters.
        func deactivate() {
            isWanted = false
            release?.cancel()
            release = Task {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                inOrder { [self] in
                    guard !isWanted else { return }
                    _ = try? await AVAudioSession.sharedInstance().deactivate(options: .notifyOthersOnDeactivation)
                }
            }
        }

        private func inOrder(_ work: @escaping () async -> Void) {
            let before = last
            last = Task {
                await before?.value
                await work()
            }
        }
    }
#else
    /// The Mac has no audio session.
    final class AudioSession: SoundSession {
        var happened: (PlayerEvent) -> Void = { _ in }
        func activate(_ done: @escaping (Bool) -> Void) { done(true) }
        func deactivate() {}
    }
#endif
