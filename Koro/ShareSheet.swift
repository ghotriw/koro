import SwiftUI

#if os(iOS)
    import UIKit
#endif

#if os(macOS)
    struct ShareSheet: View {
        @Environment(\.dismiss) private var dismiss
        let activityItems: [URL]

        var body: some View {
            HStack {
                Button("Done") { dismiss() }
                ShareLink(items: activityItems)
            }
            .padding()
        }
    }
#else
    struct ShareSheet: UIViewControllerRepresentable {
        var activityItems: [Any]
        var applicationActivities: [UIActivity]? = nil

        func makeUIViewController(context: Context) -> UIActivityViewController {
            let controller = UIActivityViewController(
                activityItems: activityItems, applicationActivities: applicationActivities)
            return controller
        }

        func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
    }
#endif
