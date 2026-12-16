#if os(iOS)
    import AVFoundation

    /// Owns activation of the shared `AVAudioSession`, keeping the blocking IPC off the main thread.
    ///
    /// - The category is set once at launch (`configure()`); setting it is cheap and doesn't interrupt other apps.
    /// - The session is activated only when playback actually starts (`acquire`), so merely opening a
    ///   reader doesn't silence another app's audio. Every `acquire` re-activates: after an interruption
    ///   (call, Siri) or a failed activation the system may have deactivated us behind our back, so no
    ///   "already active" state is cached.
    /// - When the last owner releases, deactivation (with `.notifyOthersOnDeactivation`) is deferred by a
    ///   short grace period and skipped if a new owner appeared meanwhile — moving from one reader to the
    ///   next never deactivates under a player that has just started.
    /// - All (de)activations run strictly in request order.
    final class AudioSessionController {
        static let shared = AudioSessionController()

        private static let deactivationGrace: Duration = .seconds(1)

        private var owners = Set<UUID>()
        private var pending: Task<Bool, Never>?
        private var scheduledDeactivation: Task<Void, Never>?
        private let legacyQueue = DispatchQueue(label: "koro.audio-session", qos: .userInitiated)

        private init() {}

        func configure() {
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [])
            } catch {
                print("❌ Failed to set audio session category: \(error)")
            }
        }

        /// Call when starting playback. `AVPlayer.play()` need not wait for it; the returned task
        /// yields whether activation succeeded, so the caller can fix its state if it didn't (or if a
        /// deactivation that was already in flight stopped the player meanwhile).
        @discardableResult
        func acquire(_ token: UUID) -> Task<Bool, Never> {
            owners.insert(token)
            scheduledDeactivation?.cancel()
            scheduledDeactivation = nil
            return enqueue(active: true)
        }

        /// Call when the owner's player is torn down.
        func release(_ token: UUID) {
            guard owners.remove(token) != nil, owners.isEmpty else { return }
            scheduledDeactivation?.cancel()
            scheduledDeactivation = Task {
                try? await Task.sleep(for: Self.deactivationGrace)
                guard !Task.isCancelled, owners.isEmpty else { return }
                enqueue(active: false)
            }
        }

        @discardableResult
        private func enqueue(active: Bool) -> Task<Bool, Never> {
            let previous = pending
            let queue = legacyQueue
            let task = Task {
                _ = await previous?.value
                // An owner may have acquired while this deactivation waited in line.
                if !active && !owners.isEmpty { return true }
                return await Self.apply(active: active, legacyQueue: queue)
            }
            pending = task
            return task
        }

        private nonisolated static func apply(active: Bool, legacyQueue: DispatchQueue) async -> Bool {
            let action = active ? "activation" : "deactivation"
            let session = AVAudioSession.sharedInstance()
            if #available(iOS 27.0, *) {
                do {
                    let ok =
                        active
                        ? try await session.activate()
                        : try await session.deactivate(options: .notifyOthersOnDeactivation)
                    if !ok { print("❌ Audio session \(action) did not succeed") }
                    return ok
                } catch {
                    print("❌ Audio session \(action) failed: \(error)")
                    return false
                }
            } else {
                return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    legacyQueue.async {
                        do {
                            try session.setActive(active, options: active ? [] : .notifyOthersOnDeactivation)
                            continuation.resume(returning: true)
                        } catch {
                            print("❌ Audio session \(action) failed: \(error)")
                            continuation.resume(returning: false)
                        }
                    }
                }
            }
        }
    }
#endif
