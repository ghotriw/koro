import KoroModels
import SwiftUI

/// Download state and actions for one model pack, as a form row.
struct ModelDownloadRow: View {
    let modelID: String
    let title: String
    var allowsRemoval = false

    @ObservedObject private var ttsService = TTSService.shared
    @ObservedObject private var network = NetworkMonitor.shared
    @State private var confirmsRemoval = false
    private var store: ModelStore { .shared }

    var body: some View {
        content
            // Several buttons in one form row would otherwise fire together on iOS.
            .buttonStyle(.borderless)
    }

    @ViewBuilder private var content: some View {
        switch store.state(for: modelID) {
        case .notInstalled(let bytes):
            row("\(title) needs its voice models (\(size(bytes)))") {
                Button("Download") { store.install(modelID) }
            }
        case .downloading(let completed, let total, let bytesPerSecond):
            VStack(alignment: .leading, spacing: 4) {
                row("Downloading \(title)") {
                    Button("Cancel") { store.cancel(modelID) }
                }
                // A background session waits for the network without saying so.
                progress(
                    completed, total,
                    detail: network.interfaceName == "Offline"
                        ? "Waiting for network"
                        : bytesPerSecond > 0 ? "\(size(bytesPerSecond))/s" : nil)
            }
        case .paused(let completed, let total):
            VStack(alignment: .leading, spacing: 4) {
                row("\(title) download paused") {
                    Button("Resume") { store.install(modelID) }
                    discardDownloadButton
                }
                progress(completed, total, detail: size(total))
            }
        case .verifying:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Checking \(title)…")
            }
        case .failed(let error):
            VStack(alignment: .leading, spacing: 4) {
                row(title) {
                    Button("Retry") { store.install(modelID) }
                    discardDownloadButton
                }
                Text(message(for: error))
                    .font(.footnote)
                    .foregroundColor(.red)
            }
        case .installed:
            if allowsRemoval {
                row("\(title) (\(size(store.pack(modelID)?.totalBytes ?? 0)))") {
                    Button("Delete", role: .destructive) { confirmsRemoval = true }
                        .disabled(ttsService.isGenerating)
                }
                .confirmationDialog("Delete the \(title) models?", isPresented: $confirmsRemoval) {
                    Button("Delete", role: .destructive) {
                        store.remove(modelID)
                        Task { await ttsService.unloadEngine() }
                    }
                } message: {
                    Text("Saved audio stays. Download the models again to generate speech.")
                }
            }
        }
    }

    @ViewBuilder private var discardDownloadButton: some View {
        if allowsRemoval && store.hasPartialDownload(modelID) {
            Button("Delete", role: .destructive) { confirmsRemoval = true }
                .confirmationDialog("Delete the incomplete \(title) download?", isPresented: $confirmsRemoval) {
                    Button("Delete", role: .destructive) { store.remove(modelID) }
                } message: {
                    Text("The next download will start from the beginning.")
                }
        }
    }

    private func row(_ text: String, @ViewBuilder action: () -> some View) -> some View {
        HStack {
            Text(text)
            Spacer()
            action()
        }
    }

    private func progress(_ completed: Int64, _ total: Int64, detail: String?) -> some View {
        let fraction = total > 0 ? Double(completed) / Double(total) : 0
        return VStack(alignment: .leading, spacing: 2) {
            ProgressView(value: fraction)
            Text(
                [fraction.formatted(.percent.precision(.fractionLength(0))), detail]
                    .compactMap { $0 }.joined(separator: " • ")
            )
            .font(.footnote.monospacedDigit())
            .foregroundColor(.secondary)
        }
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func message(for error: ModelStoreError) -> String {
        switch error {
        case .insufficientSpace(let required): "Not enough space. Free at least \(size(required))."
        case .checksumMismatch: "A downloaded file is damaged. Try again."
        case .http(let status, let path): "The server answered \(status) for \((path as NSString).lastPathComponent)."
        case .network(let description): description
        case .invalidManifest, .unknownModel: "This version of Koro cannot download these models."
        }
    }
}
