import KoroBindings
import SwiftUI

struct SettingsScreen: View {
    @AppStorage("appearance") private var appearance = AppAppearance.system
    let models: ModelsModel
    let player: PlayerModel
    let sync: SyncModel?

    var body: some View {
        Form {
            Section {
                Picker("Appearance", selection: $appearance) {
                    ForEach(AppAppearance.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }
            VoiceSection(
                voice: player.voice, voices: models.facts.voices,
                // One from another device or version has none here.
                speeds: models.facts.speeds[player.voice.voice] ?? [player.voice.speed],
                footer: "Reads whatever has no audio and no voice of its own."
            ) { player.choose($0) }
            RecordingSettingsSection()
            if let sync { SyncSection(sync: sync) }
            Section {
                ForEach(models.facts.names, id: \.self) { ModelRow(name: $0, models: models, deletes: true) }
            } header: {
                Text("Models")
            } footer: {
                Text("They work on this device, without a network. Audio that was made stays when they are deleted.")
            }
        }
        .task { await sync?.open() }
        .koroControls()
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .inlineTitle()
    }
}

struct SettingsSheet: View {
    let models: ModelsModel
    let player: PlayerModel
    let sync: SyncModel?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SettingsScreen(models: models, player: player, sync: sync)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

/// Chooses a voice and its speed.
struct VoiceSection: View {
    let voice: Speech
    let voices: [Voice]
    let speeds: [Double]
    let footer: LocalizedStringKey
    let choose: (Speech) -> Void

    var body: some View {
        Section {
            Picker("Voice", selection: Binding { voice.voice } set: { choose(Speech(voice: $0, speed: voice.speed)) }) {
                // One from another device or version is kept.
                if !voices.contains(where: { $0.id == voice.voice }) {
                    Text("\(voice.voice) (not available)").tag(voice.voice)
                }
                group("American, women", "en-US", isFemale: true)
                group("American, men", "en-US", isFemale: false)
                group("British, women", "en-GB", isFemale: true)
                group("British, men", "en-GB", isFemale: false)
            }
            Picker("Speed of Speech", selection: Binding { nearest } set: { choose(Speech(voice: voice.voice, speed: $0)) }) {
                ForEach(speeds, id: \.self) { Text("\($0.formatted())×").tag($0) }
            }
        } header: {
            Text("Voice")
        } footer: {
            Text(footer)
        }
    }

    private var nearest: Double { speeds.min { abs($0 - voice.speed) < abs($1 - voice.speed) } ?? voice.speed }

    private func group(_ title: LocalizedStringKey, _ locale: String, isFemale: Bool) -> some View {
        Section(title) {
            ForEach(voices.filter { $0.locale == locale && $0.isFemale == isFemale }, id: \.id) { Text($0.name).tag($0.id) }
        }
    }
}

/// What there is of a model, and what can be done about it.
struct ModelRow: View {
    let name: String
    let models: ModelsModel
    /// Also offers to delete it.
    var deletes = false
    var forPlayback = false
    @State private var asks = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    if forPlayback {
                        Text("English voices").fontWeight(.semibold)
                    } else {
                        Text(ModelsModel.title(name))
                    }
                    if let detail { Text(detail).font(.footnote).foregroundStyle(isFailed ? .red : .secondary) }
                }
                Spacer(minLength: 0)
                if forPlayback {
                    buttons.buttonStyle(.borderedProminent).tint(Color(KoroTheme.buttonFill))
                } else {
                    buttons.koroActionText()
                }
            }
            if case .loading(let loaded, let size, _) = status {
                ProgressView(value: Double(loaded), total: Double(max(size, 1)))
                    .koroControls()
                    .accessibilityLabel("Loaded")
            }
        }
        // Otherwise a tap on the row of a form presses all of them.
        .buttonStyle(.borderless)
        .alert("Delete this model?", isPresented: $asks) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                Task { do { try await models.delete(name) } catch { problem = error.text } }
            }
        } message: {
            Text("It can be downloaded again.")
        }
        .alert("The model was not deleted", isPresented: .isSet($problem), presenting: problem) { _ in } message: { Text($0) }
    }

    private var status: ModelsModel.Status? { models.statuses[name] }
    private var isFailed: Bool { if case .failed = status { true } else { false } }

    @ViewBuilder private var buttons: some View {
        switch status {
        case .missing: Button("Download") { models.load(name) }
        case .paused:
            Button("Resume") { models.load(name) }
            delete
        case .loading: Button("Pause") { models.pause(name) }
        case .checking, nil: ProgressView().controlSize(.small)
        case .installed(_, let isOld):
            if isOld { Button("Update") { models.load(name) } }
            delete
        case .failed:
            Button("Try Again") { models.load(name) }
            delete
        }
    }

    @ViewBuilder private var delete: some View {
        if deletes { Button("Delete", role: .destructive) { asks = true } }
    }

    private var detail: String? {
        switch status {
        case .missing(let size): Self.size(size)
        case .paused(0, let size): String(localized: "Paused, \(Self.size(size))")
        case .paused(let loaded, let size): String(localized: "Paused at \(Self.size(loaded)) of \(Self.size(size))")
        case .loading(let loaded, let size, let perSecond):
            if models.isOffline {
                String(localized: "Waiting for the network")
            } else if perSecond > 0 {
                String(localized: "\(Self.size(loaded)) of \(Self.size(size)), \(Self.size(perSecond)) a second")
            } else {
                String(localized: "\(Self.size(loaded)) of \(Self.size(size))")
            }
        case .checking: String(localized: "Checking")
        case .installed(let size, let isOld):
            isOld ? String(localized: "\(Self.size(size)), a newer one is available") : Self.size(size)
        case .failed(let reason): reason
        case nil: nil
        }
    }

    private static func size(_ bytes: UInt64) -> String { Int64(clamping: bytes).formatted(.byteCount(style: .file)) }
}
