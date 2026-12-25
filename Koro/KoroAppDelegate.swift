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
#else
    import AppKit

    final class KoroAppDelegate: NSObject, NSApplicationDelegate {
        var library: LibraryLauncher? {
            didSet { takeOpenedFiles() }
        }
        /// Files opened before there was a window.
        private var openedFiles: [URL] = []

        /// Instead of `onOpenURL`, which gets only one of several files opened together.
        func application(_ application: NSApplication, open urls: [URL]) {
            openedFiles += urls
            takeOpenedFiles()
        }

        private func takeOpenedFiles() {
            guard let library, !openedFiles.isEmpty else { return }
            library.open(openedFiles)
            openedFiles = []
        }

        /// Quitting waits a little for changes that are not in the sync folder yet. The next launch publishes the rest.
        func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
            guard let publishing = library?.finish() else { return .terminateNow }
            var hasReplied = false
            func reply() {
                guard !hasReplied else { return }
                hasReplied = true
                sender.reply(toApplicationShouldTerminate: true)
            }
            Task {
                await publishing.value
                reply()
            }
            Task {
                try? await Task.sleep(for: .seconds(5))
                reply()
            }
            return .terminateLater
        }
    }
#endif
