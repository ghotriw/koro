import KoroBindings
import SwiftUI

/// The part of the settings about sharing the library.
struct SyncSection: View {
    @Bindable var sync: SyncModel

    var body: some View {
        Section {
            if let found = sync.found {
                choice(found)
            } else if sync.isConnected {
                connected
            } else {
                ChooseFolder(sync: sync)
            }
            if sync.isLooking {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking into the folder")
                    if sync.isChoosing, sync.found == nil {
                        Spacer()
                        Button("Cancel") { sync.forgetChoice() }.buttonStyle(.borderless)
                    }
                }
            }
            if let problem = sync.problem { Text(problem).foregroundStyle(.red) }
        } header: {
            Text("iCloud Drive")
        } footer: {
            Text(explanation)
        }
        if let devices = sync.summary?.outcome.devices, !devices.isEmpty {
            Section("Other Devices") {
                ForEach(devices, id: \.id) { device in
                    LabeledContent(name(of: device)) {
                        Text(state(of: device))
                        ForgetDevice(sync: sync, id: device.id, name: name(of: device))
                    }
                }
            }
        }
    }

    private var explanation: LocalizedStringKey {
        sync.isConnected
            ? "Choose the same folder on every device. Koro syncs by itself only while it is open. iCloud then uploads the files."
            : "Shares the library through a folder in iCloud Drive. Create an empty folder there, such as “Koro”, and choose it on each of your devices."
    }

    @ViewBuilder private func choice(_ found: SyncModel.Found) -> some View {
        switch found.kind {
        case .nothing:
            Text("“\(found.name)” is empty. Create the library on one device only. If you did that on another device, wait until iCloud brings it, and choose the folder again.")
            Button("Create Library Here") { Task { await sync.connect() } }.disabled(sync.isLooking)
        case .library:
            Text("“\(found.name)” holds a library of Koro. It will be merged with the one on this device.")
            Button("Sync with This Library") { Task { await sync.connect() } }.disabled(sync.isLooking)
        }
        // Before the first sync, which would carry all of it.
        syncsAudio
        Button("Cancel", role: .cancel) { sync.forgetChoice() }
    }

    private var syncsAudio: some View {
        Toggle("Sync Audio", isOn: $sync.syncsAudio).disabled(sync.isSyncing || sync.isLooking)
    }

    @ViewBuilder private var connected: some View {
        LabeledContent("Folder", value: sync.folderName ?? String(localized: "Not available"))
        if sync.isSyncing {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(progress).monospacedDigit()
                Spacer()
                Button("Stop") { sync.stop() }.buttonStyle(.borderless)
            }
        } else {
            Button("Sync Now") { Task { await sync.sync() } }.disabled(sync.isLooking || sync.folderName == nil)
        }
        if let summary = sync.summary { result(summary) }
        if let space = sync.summary?.outcome.space {
            LabeledContent("Space in iCloud Drive") { Text(Int64(clamping: space.total), format: .byteCount(style: .file)) }
            if space.unneeded > 0 { CleanUp(sync: sync, size: space.unneeded) }
        }
        Toggle("Sync Automatically", isOn: $sync.syncsAutomatically)
        syncsAudio
        if sync.folderName == nil { ChooseFolder(sync: sync) }
        StopSyncing(sync: sync)
    }

    @ViewBuilder private func result(_ summary: SyncModel.Summary) -> some View {
        LabeledContent("Last Sync") { Text(summary.date, format: .dateTime.hour().minute()) }
        let outcome = summary.outcome
        if !outcome.isComplete {
            Text(
                sync.syncsAutomatically
                    ? "Some files are still on their way from iCloud. Koro takes them when they arrive."
                    : "Some files are still on their way from iCloud. Sync again later."
            ).foregroundStyle(.secondary)
        }
        if !outcome.blocked.isEmpty {
            Text("Two devices have different recordings for \(list(outcome.blocked)), or another text. Each keeps its own until you remove one.")
                .foregroundStyle(.secondary)
        }
        if !outcome.leftOut.isEmpty {
            Text("Not shared, since files on this device are damaged: \(list(outcome.leftOut)).").foregroundStyle(.red)
        }
    }

    private var progress: LocalizedStringKey {
        switch sync.step {
        case .fetching(let done, let total) where total > 0: "Getting file \(Int(done) + 1) of \(Int(total))"
        case .publishing(let done, let total) where total > 0: "Sharing file \(min(Int(done) + 1, Int(total))) of \(Int(total))"
        case .cleaning: "Cleaning up"
        default: "Syncing"
        }
    }

    private func list(_ names: [String]) -> String {
        let quoted = names.prefix(5).map { "“\($0)”" }
        return (quoted + (names.count > 5 ? [String(localized: "\(names.count - 5) more")] : [])).formatted(.list(type: .and))
    }

    private func name(of device: SeenDevice) -> String { device.name ?? String(localized: "Unknown device") }

    private func state(of device: SeenDevice) -> String {
        switch device.state {
        case .merged: device.publishedAt.map { Date(milliseconds: $0).formatted(date: .abbreviated, time: .shortened) } ?? ""
        case .coming: String(localized: "Still arriving")
        case .damaged: String(localized: "Arrived damaged")
        case .otherFormat(let isNewer): isNewer ? String(localized: "Update Koro here") : String(localized: "Update Koro there")
        }
    }
}

// Rows of their own: what is put on a section goes on each of its rows, and a picker that every row presents closes at once.

private struct ChooseFolder: View {
    let sync: SyncModel
    @State private var isOpen = false

    var body: some View {
        Button("Choose Folder…") { isOpen = true }
            .disabled(sync.isLooking)
            .fileImporter(isPresented: $isOpen, allowedContentTypes: [.folder]) { result in
                if case .success(let folder) = result { Task { await sync.choose(folder) } }
            }
    }
}

private struct StopSyncing: View {
    let sync: SyncModel
    @State private var asks = false

    var body: some View {
        Button("Stop Syncing…", role: .destructive) { asks = true }
            .disabled(sync.isSyncing || sync.isLooking)
            .alert("Stop syncing?", isPresented: $asks) {
                Button("Cancel", role: .cancel) {}
                Button("Stop Syncing", role: .destructive) { Task { await sync.disconnect() } }
            } message: {
                Text("The library on this device and the files in iCloud Drive stay as they are.")
            }
    }
}

private struct CleanUp: View {
    let sync: SyncModel
    let size: UInt64
    @State private var asks = false

    var body: some View {
        LabeledContent("No Longer Needed") {
            Text(Int64(clamping: size), format: .byteCount(style: .file))
            Button("Delete Now…") { asks = true }
                .buttonStyle(.borderless)
                .disabled(sync.isSyncing || sync.isLooking)
                .alert("Delete files that are not needed?", isPresented: $asks) {
                    Button("Cancel", role: .cancel) {}
                    Button("Delete", role: .destructive) { Task { await sync.sync(.cleanUp) } }
                } message: {
                    Text(explanation)
                }
        }
    }

    private var explanation: String {
        let names = (sync.summary?.outcome.devices ?? []).compactMap(\.name).map { "“\($0)”" }.formatted(.list(type: .and))
        let devices =
            names.isEmpty
            ? String(localized: "No other device shares this folder yet. If you use one, cancel and sync it first.")
            : String(localized: "They belong to nothing on this device or on \(names). If you use another device, cancel and sync it first.")
        return devices + " " + String(localized: "Koro deletes such files by itself after 7 days. This cannot be undone.")
    }
}

private struct ForgetDevice: View {
    @Bindable var sync: SyncModel
    let id: String
    let name: String
    @State private var asks = false

    var body: some View {
        Button("Forget…") { asks = true }
            .buttonStyle(.borderless)
            .disabled(sync.isSyncing || sync.isLooking)
            .accessibilityLabel("Forget \(name)")
            .alert("Forget “\(name)”?", isPresented: $asks) {
                Button("Cancel", role: .cancel) {}
                Button("Forget", role: .destructive) { Task { await sync.sync(.forget(device: id, anyway: false)) } }
            } message: {
                Text("For a device you no longer use. What it shared stays in your library. If it syncs again, it comes back.")
            }
            .alert("“\(name)” was not forgotten", isPresented: isKept, presenting: sync.notForgotten) { _ in
                Button("Cancel", role: .cancel) {}
                Button("Forget Anyway", role: .destructive) { Task { await sync.sync(.forget(device: id, anyway: true)) } }
            } message: {
                Text(explanation(of: $0.reason))
            }
    }

    private var isKept: Binding<Bool> {
        Binding { sync.notForgotten?.device.id == id } set: { if !$0 { sync.notForgotten = nil } }
    }

    private func explanation(of reason: DeviceKept) -> LocalizedStringKey {
        switch reason {
        case .hasMore:
            "It shared something this device does not have: files that have not arrived, or its own recording of a text. If you forget it anyway, that is lost."
        case .arriving: "Its latest changes have not arrived from iCloud. Try again later. If you forget it anyway, they are lost."
        case .unusable:
            "What it shared last is damaged or from another version of Koro. If you forget it anyway, what is not here yet is lost."
        }
    }
}
