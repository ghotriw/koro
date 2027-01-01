#if os(iOS)
    import UIKit
#endif

/// Time that the system gives an app which is not on the screen and does not sound.
protocol BackgroundTime: AnyObject {
    /// Once, until it is let go. `expires` is called when there is no more, and it has to be let go before that returns.
    func hold(_ expires: @escaping @MainActor @Sendable () -> Void)
    func letGo()
}

#if os(iOS)
    final class BackgroundTask: BackgroundTime {
        private var id = UIBackgroundTaskIdentifier.invalid
        private let name: String

        init(_ name: String) { self.name = name }

        func hold(_ expires: @escaping @MainActor @Sendable () -> Void) {
            guard id == .invalid else { return }
            id = UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expires)
        }

        func letGo() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }
#endif
