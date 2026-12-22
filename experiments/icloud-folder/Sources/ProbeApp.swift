import SwiftUI
import UniformTypeIdentifiers

@main
struct ProbeApp: App {
    var body: some Scene {
        WindowGroup { ProbeView() }
    }
}

struct ProbeView: View {
    @State private var model = ProbeModel()
    @State private var choosing = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(model.folder?.lastPathComponent ?? "No folder").font(.headline)
                if model.isWorking { ProgressView().controlSize(.small) }
                Spacer()
                Text(ProbeModel.build).font(.caption).foregroundStyle(.secondary)
            }
            if !model.confirmedBy.isEmpty {
                Label(
                    "Two-way exchange: \(model.confirmedBy.joined(separator: ", "))",
                    systemImage: "checkmark.circle.fill"
                )
                .foregroundStyle(.green)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150))], spacing: 8) {
                button("1. Choose Folder") { choosing = true }
                button("2. Write Marker") { model.writeMarker() }
                button("3. Check Others") { model.check() }
                button("4. Write 100 MB") { model.writeObject() }
                button("5. Verify Objects") { model.verifyObjects() }
                button("6. Evict Objects") { model.evictObjects() }
                button("File States") { model.listStates() }
                button("Clear Log") { model.clearLog() }
            }
            ShareLink("Share Log", item: model.lines.joined(separator: "\n"))
            ScrollView {
                Text(model.lines.suffix(400).joined(separator: "\n"))
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .defaultScrollAnchor(.bottom)
        }
        .padding()
        #if os(macOS)
            .frame(minWidth: 640, minHeight: 520)
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
                switch result {
                case .success(let url): model.choose(url)
                case .failure(let error): model.log("✗ Picker: \(error.localizedDescription)")
                }
            }
        #else
            .sheet(isPresented: $choosing) { FolderPicker { model.choose($0) } }
        #endif
        .onChange(of: phase, initial: true) { _, phase in model.watch(phase != .background) }
        .task(id: phase) {
            // Whether changes arrive while the app is open, without a tap.
            while phase == .active, !Task.isCancelled {
                model.check(quiet: true)
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    private func button(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).frame(maxWidth: .infinity) }.buttonStyle(.bordered)
    }
}

#if os(iOS)
    /// The picker Koro would use: the folder itself, not a copy.
    private struct FolderPicker: UIViewControllerRepresentable {
        let picked: (URL) -> Void

        func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
            picker.delegate = context.coordinator
            return picker
        }

        func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}
        func makeCoordinator() -> Coordinator { Coordinator(picked: picked) }

        final class Coordinator: NSObject, UIDocumentPickerDelegate {
            let picked: (URL) -> Void
            init(picked: @escaping (URL) -> Void) { self.picked = picked }

            func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
                urls.first.map(picked)
            }
        }
    }
#endif
