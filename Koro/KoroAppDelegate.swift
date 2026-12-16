#if os(iOS)
    import KoroModels
    import UIKit

    final class KoroAppDelegate: NSObject, UIApplicationDelegate {
        /// The system relaunched or woke the app to report model downloads.
        func application(
            _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
            completionHandler: @escaping () -> Void
        ) {
            guard identifier.hasSuffix(".models") else {
                completionHandler()
                return
            }
            ModelStore.shared.backgroundEventsCompletion = completionHandler
        }
    }
#endif
