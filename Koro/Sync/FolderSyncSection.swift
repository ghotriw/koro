import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// The part of the sync screen about the iCloud Drive folder.
struct FolderSyncSection: View {
    @Bindable var controller: FolderSyncController
    @Environment(\.modelContext) private var modelContext
    @State private var isChoosing = false
    @State private var isDisconnecting = false

    var body: some View {
        Section {
            if controller.isPreparing {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Looking into the folder…")
                    Spacer()
                    Button("Cancel") { controller.cancelChoice() }
                }
            } else if let found = controller.found {
                choice(found)
            } else if controller.isConnected {
                connected
            } else {
                Button("Choose Folder…", systemImage: "folder.badge.plus") { isChoosing = true }
            }
            if let error = controller.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            #if os(macOS)
                // A list's footer keeps to one line on the Mac.
                Text(explanation)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            #endif
        } header: {
            Text("iCloud Drive")
        } footer: {
            #if os(iOS)
                Text(explanation)
            #endif
        }
        .onAppear {
            controller.open()
            controller.measure()
        }
        #if os(iOS)
            .sheet(isPresented: $isChoosing) {
                FolderPicker { url in
                    isChoosing = false
                    if let url { Task { await controller.choose(url) } }
                }
                .ignoresSafeArea()
            }
        #else
            .fileImporter(isPresented: $isChoosing, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { Task { await controller.choose(url) } }
            }
        #endif
        .confirmationDialog(
            "Stop syncing through this folder?", isPresented: $isDisconnecting, titleVisibility: .visible
        ) {
            Button("Stop Syncing", role: .destructive) { controller.disconnect() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The library on this device and the files in iCloud Drive stay as they are.")
        }

        if let summary = controller.summary, !summary.devices.isEmpty {
            Section("Other Devices") {
                ForEach(summary.devices) { device in
                    LabeledContent(device.name) {
                        Text(device.publishedAt, format: .dateTime.day().month().hour().minute())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var explanation: String {
        if controller.isConnected || controller.found != nil {
            return
                "Choose the same folder on every device. Keep Koro open until the sync ends; iCloud then uploads the "
                + "files on its own. Automatic syncs run while Koro is open."
        }
        return "Syncs your library through a folder in iCloud Drive. Create an empty folder there, such as “Koro”, and "
            + "choose it on each of your devices. Make a backup first."
    }

    @ViewBuilder
    private func choice(_ found: FolderSyncController.Found) -> some View {
        let name = controller.folderName ?? ""
        switch found {
        case .nothing:
            Text(
                "“\(name)” holds no Koro library. Create one only on your first device. If you did that on another device, "
                    + "wait until iCloud brings it and choose the folder again."
            )
            .fixedSize(horizontal: false, vertical: true)
            Button("Create Library Here") { Task { await controller.createLibrary() } }
                .disabled(controller.isPreparing)
        case .library(let library):
            Text(
                "“\(name)” holds a Koro library created on \(library.createdAt.formatted(date: .abbreviated, time: .shortened)). "
                    + "Syncing merges it with the library on this device."
            )
            .fixedSize(horizontal: false, vertical: true)
            Button("Sync with This Library") { controller.join() }
        }
        Button("Cancel", role: .cancel) { controller.cancelChoice() }
    }

    @ViewBuilder private var connected: some View {
        LabeledContent("Folder", value: controller.folderName ?? "Not available")
        if controller.isSyncing {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                if let progress = controller.progress {
                    Text("Adding file \(progress.done) of \(progress.total)…")
                        .monospacedDigit()
                } else {
                    Text("Syncing…")
                }
                Spacer()
                Button("Stop") { controller.cancel() }
            }
        } else {
            Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") { controller.sync(modelContext) }
                .disabled(!controller.canSync)
        }
        if let summary = controller.summary { result(summary) }
        if let usage = controller.usage {
            LabeledContent("Space in iCloud Drive") {
                Text(usage.total, format: .byteCount(style: .file))
            }
            LabeledContent("Copies on This Device") {
                Text(usage.local, format: .byteCount(style: .file))
            }
        }
        Toggle("Sync Automatically", isOn: $controller.syncsAutomatically)
        Toggle("Sync Audio", isOn: $controller.syncsAudio)
            .disabled(controller.isSyncing)
        Button("Choose Folder Again…") { isChoosing = true }
            .disabled(controller.isSyncing)
        Button("Stop Syncing Through This Folder…", role: .destructive) { isDisconnecting = true }
            .disabled(controller.isSyncing)
    }

    @ViewBuilder
    private func result(_ summary: FolderSyncController.Summary) -> some View {
        LabeledContent("Last Sync") {
            Text(summary.date, format: .dateTime.hour().minute().second())
                .foregroundStyle(.secondary)
        }
        if summary.waiting > 0 || summary.missing > 0 {
            Label(
                controller.syncsAutomatically
                    ? "Some changes are still on their way from iCloud. Koro will take them when they arrive."
                    : "Some changes are still on their way from iCloud. Sync again later.",
                systemImage: "icloud.and.arrow.down"
            )
            .foregroundStyle(.secondary)
        }
        if summary.omitted > 0 {
            Label(
                "\(summary.omitted) items were not shared: their files on this device are damaged.",
                systemImage: "exclamationmark.triangle"
            )
            .foregroundStyle(.orange)
        }
    }
}

#if os(iOS)
    /// Picks the folder itself, not a copy. In LiveContainer it needs the app's “Fix File Picker” setting.
    private struct FolderPicker: UIViewControllerRepresentable {
        let picked: (URL?) -> Void

        func makeCoordinator() -> Coordinator { Coordinator(picked: picked) }

        func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
            picker.delegate = context.coordinator
            return picker
        }

        func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

        final class Coordinator: NSObject, UIDocumentPickerDelegate {
            let picked: (URL?) -> Void

            init(picked: @escaping (URL?) -> Void) { self.picked = picked }

            func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
                picked(urls.first)
            }

            func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { picked(nil) }
        }
    }
#endif
