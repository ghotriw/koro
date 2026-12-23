import AVFoundation

/// The player's hold on the audio session, and what the system says about it: interruptions, whether to go on after
/// one, and unplugged headphones. It asks the player to pause or play through the actions given to `observe` and keeps
/// nothing else of its state. macOS has no audio session: there only the hold is kept.
final class PlaybackAudioSession {
    /// Asked for and not let go.
    private(set) var isHeld = false
    /// An interruption paused the player, and nothing was decided by the user since.
    private var resumesAfterInterruption = false
    private var interrupt: () -> Bool = { false }
    private var resume: () -> Void = {}
    private var outputLost: () -> Void = {}

    #if os(iOS)
        /// Identifies this player to `AudioSessionController`.
        private let token = UUID()
        private var sessionObservers: [NotificationCenter.ObservationToken] = []
        private var routeObserver: NSObjectProtocol?
    #endif

    isolated deinit {
        #if os(iOS)
            for observer in sessionObservers { NotificationCenter.default.removeObserver(observer) }
            if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        #endif
    }

    /// - Parameters:
    ///   - interrupt: pauses the player and tells whether it was playing.
    ///   - resume: plays again after an interruption.
    ///   - outputLost: the headphones were unplugged.
    func observe(
        interrupt: @escaping () -> Bool, resume: @escaping () -> Void, outputLost: @escaping () -> Void
    ) {
        self.interrupt = interrupt
        self.resume = resume
        self.outputLost = outputLost
        #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            sessionObservers = [
                NotificationCenter.default.addObserver(of: session, for: .didBecomeInactive) { [weak self] message in
                    // Our own deactivations (pause, release) aren't interruptions.
                    guard case .systemInterruption = message.deactivationResult else { return }
                    self?.interruptionBegan()
                },
                NotificationCenter.default.addObserver(of: session, for: .resumptionRecommendation) {
                    [weak self] message in
                    self?.interruptionEnded(shouldResume: message.recommendation == .shouldResume)
                },
            ]
            routeObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
            ) { [weak self] notification in
                let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
                // The system stops the player by itself, and it must not come back.
                MainActor.assumeIsolated { self?.outputLost() }
            }
        #endif
    }

    /// Call when starting to play. The player need not wait: `activated` tells later whether it worked, so that the
    /// caller can put its state right.
    func acquire(activated: @escaping (Bool) -> Void) {
        isHeld = true
        #if os(iOS)
            let activation = AudioSessionController.shared.acquire(token)
            Task { activated(await activation.value) }
        #endif
    }

    func release() {
        isHeld = false
        forgetInterruption()
        #if os(iOS)
            AudioSessionController.shared.release(token)
        #endif
    }

    /// The player was paused for another reason: the end of the interruption does not start it.
    func forgetInterruption() {
        resumesAfterInterruption = false
    }

    /// Calls and Siri pause the player and deactivate the session; the next Play acquires it again.
    func interruptionBegan() {
        // Pausing forgets an interruption, so this one is noted after it.
        resumesAfterInterruption = interrupt()
    }

    func interruptionEnded(shouldResume: Bool) {
        if resumesAfterInterruption && shouldResume { resume() }
        resumesAfterInterruption = false
    }
}
