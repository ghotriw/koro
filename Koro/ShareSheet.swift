import KoroLibrary
import SwiftUI

#if os(iOS)
    import UIKit
#endif

/// Shares archives made in a `ScratchFolder`. On iOS they are removed once they are shared or the sheet is closed. The Mac
/// does not tell when the other app has read them, so there they stay until the next launch.
#if os(macOS)
    struct ShareSheet: View {
        @Environment(\.dismiss) private var dismiss
        let archives: [URL]

        var body: some View {
            HStack {
                Button("Done") { dismiss() }
                ShareLink(items: archives)
            }
            .padding()
        }
    }
#else
    struct ShareSheet: UIViewControllerRepresentable {
        let archives: [URL]

        func makeUIViewController(context: Context) -> UIActivityViewController {
            let controller = UIActivityViewController(activityItems: archives, applicationActivities: nil)
            controller.completionWithItemsHandler = { [archives] activity, completed, _, _ in
                // After an activity that was given up the sheet is still open, and what was copied can be read later.
                guard activity == nil || (completed && activity != .copyToPasteboard) else { return }
                for archive in archives { ScratchFolder.remove(containing: archive) }
            }
            return controller
        }

        func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
    }
#endif
