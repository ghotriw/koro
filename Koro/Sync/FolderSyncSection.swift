import KoroLibrary
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// The part of the sync screen about the iCloud Drive folder.
struct FolderSyncSection: View {
    @Bindable var controller: FolderSyncController
    @Environment(\.modelContext) private var modelContext
    @Binding var prompts: FolderSyncPrompts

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
                Button("Choose Folder…", systemImage: "folder.badge.plus") { prompts.isChoosing = true }
            }
            if controller.waitsToChoose {
                HStack {
                    Text("The folder you chose is opened when this sync ends.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { controller.cancelChoice() }
                }
            }
            if let error = controller.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if controller.canReplaceRecord {
                Button("Replace This Device’s Record…", role: .destructive) { prompts.isReplacing = true }
                    .disabled(!controller.canSync)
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

        if !controller.devices.isEmpty {
            Section("Other Devices") {
                ForEach(controller.devices) { device in
                    LabeledContent(device.name) {
                        Group {
                            if let date = device.publishedAt {
                                Text(date, format: .dateTime.day().month().hour().minute())
                            } else {
                                Text("Not read yet")
                            }
                        }
                        .foregroundStyle(.secondary)
                        Button("Forget…") { prompts.forgetting = device }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.tint)
                            .disabled(!controller.canSync)
                            .accessibilityLabel("Forget \(device.name)")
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
        if let unneeded = controller.summary?.unneeded, unneeded > 0 {
            LabeledContent("Not Needed Any More") {
                Text(unneeded, format: .byteCount(style: .file))
                Button("Delete Now…") { prompts.isCleaning = true }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.tint)
                    .disabled(!controller.canSync)
            }
        }
        Toggle("Sync Automatically", isOn: $controller.syncsAutomatically)
        Toggle("Sync Audio", isOn: $controller.syncsAudio)
            .disabled(controller.isSyncing)
        Button("Choose Folder Again…") { prompts.isChoosing = true }
            .disabled(controller.isSyncing)
        Button("Stop Syncing Through This Folder…", role: .destructive) { prompts.isDisconnecting = true }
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

/// What the sync screen asks, one at a time.
struct FolderSyncPrompts {
    var isChoosing = false
    var isDisconnecting = false
    var isCleaning = false
    var isReplacing = false
    var forgetting: FolderSyncController.Summary.Device?
}

/// The folder picker and the questions of `FolderSyncSection`. They go on the list: what is put on a section goes on each
/// of its rows, and a picker presented by every row at once closes right away.
struct FolderSyncDialogs: ViewModifier {
    @Bindable var controller: FolderSyncController
    @Binding var prompts: FolderSyncPrompts
    @Environment(\.modelContext) private var modelContext

    func body(content: Content) -> some View {
        content
            .onAppear {
                controller.open()
                controller.measure()
            }
            #if os(iOS)
                .sheet(isPresented: $prompts.isChoosing) {
                    FolderPicker { url in
                        prompts.isChoosing = false
                        if let url { Task { await controller.choose(url) } }
                    }
                    .ignoresSafeArea()
                }
            #else
                .fileImporter(isPresented: $prompts.isChoosing, allowedContentTypes: [.folder]) { result in
                    if case .success(let url) = result { Task { await controller.choose(url) } }
                }
            #endif
            .confirmationDialog(
                "Stop syncing through this folder?", isPresented: $prompts.isDisconnecting, titleVisibility: .visible
            ) {
                Button("Stop Syncing", role: .destructive) { controller.disconnect() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The library on this device and the files in iCloud Drive stay as they are.")
            }
            .confirmationDialog(
                "Delete files that are not needed?", isPresented: $prompts.isCleaning, titleVisibility: .visible
            ) {
                Button("Delete from iCloud Drive", role: .destructive) {
                    controller.sync(modelContext, cleansUpNow: true)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(cleaningExplanation)
            }
            .confirmationDialog(
                "Replace this device’s record?", isPresented: $prompts.isReplacing, titleVisibility: .visible
            ) {
                Button("Replace", role: .destructive) { controller.sync(modelContext, replacesRecord: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(
                    "Koro will write it again from the library on this device. Do this only if that library is complete: what "
                        + "only the old record names is lost. This cannot be undone.")
            }
            .confirmationDialog(
                "“\(controller.notForgotten?.device.name ?? "")” was not forgotten",
                isPresented: Binding(
                    get: { controller.notForgotten != nil }, set: { if !$0 { controller.notForgotten = nil } }),
                titleVisibility: .visible, presenting: controller.notForgotten
            ) { answer in
                Button("Forget Anyway", role: .destructive) {
                    controller.sync(modelContext, forgets: answer.device, forgetsAnyway: true)
                }
                Button("Cancel", role: .cancel) {}
            } message: { answer in
                Text(
                    answer.problem == .isUnusable
                        ? "Its record in the folder is damaged or of another version of Koro, and stops every sync. If you forget "
                            + "it anyway, what it shared last and is not here yet is lost."
                        : answer.problem == .hasMore
                            ? "It shared something this device does not have: files that have not arrived, or its own recording "
                                + "of an entry. If you forget it anyway, that is lost."
                            : "Its latest changes have not arrived from iCloud. Try again later. If you forget it anyway, they are "
                                + "lost.")
            }
            .confirmationDialog(
                "Forget “\(prompts.forgetting?.name ?? "")”?",
                isPresented: Binding(get: { prompts.forgetting != nil }, set: { if !$0 { prompts.forgetting = nil } }),
                titleVisibility: .visible, presenting: prompts.forgetting
            ) { device in
                Button("Forget This Device", role: .destructive) {
                    controller.sync(modelContext, forgets: device)
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text(
                    "For a device you no longer use. What it shared stays in your library. Changes it did not share are not "
                        + "known here. If it syncs again, it comes back.")
            }
    }

    private var cleaningExplanation: String {
        let names = controller.devices.map { "“\($0.name)”" }.formatted(.list(type: .and))
        let devices =
            names.isEmpty
            ? "No other device shares this folder yet. If you use one, cancel and sync it first."
            : "They belong to nothing on this device or on \(names). If you use another device, cancel and sync it first."
        return devices + " Koro deletes such files on its own after 7 days. This cannot be undone."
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
