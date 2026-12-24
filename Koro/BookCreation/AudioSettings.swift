import AudioProcessing
import SwiftUI

/// The speed of the saved audio, chosen from `speeds`. A saved speed between them shows and
/// applies as the nearest one.
struct AudioSpeedSection: View {
    /// 0.5× to 2× in steps of 0.05.
    static let continuousSpeeds = (10...40).map { Double($0) / 20 }

    @Binding var speed: Double
    var speeds = Self.continuousSpeeds
    var footer = "This speed is applied to the saved audio."
    /// Told when a drag of the slider starts (true) and ends (false), for a caller that saves only the end.
    var onEditingChanged: (Bool) -> Void = { _ in }

    private var index: Int {
        speeds.indices.min { abs(speeds[$0] - speed) < abs(speeds[$1] - speed) } ?? 0
    }

    var body: some View {
        Section {
            HStack {
                Text("Speed")
                Slider(
                    value: Binding(get: { Double(index) }, set: { speed = speeds[Int($0.rounded())] }),
                    in: 0...Double(speeds.count - 1), step: 1
                ) {
                    Text("Audio speed")
                } onEditingChanged: {
                    onEditingChanged($0)
                }
                .labelsHidden()
                Text("\(speeds[index], format: .number.precision(.fractionLength(1...2)))×")
                    .monospacedDigit()
                    .fixedSize()
            }
        } footer: {
            Text(footer)
        }
    }
}

/// Where the app's voice and speed are kept on this device, and what each engine starts with and remembers.
nonisolated enum RememberedSpeech {
    static let voiceKey = "lastSelectedVoice"
    static let speedKey = "lastSelectedSpeed"

    /// The app's voice until the user chooses one. Phonon is faster than Kokoro and takes less memory.
    static var initialVoice: String { defaultPhonon }

    static let defaultKokoro = "af_heart"
    static var defaultPhonon: String { PhononVoices.idPrefix + "Teddy" }

    static func key(for kind: SpeechEngineKind) -> String {
        kind == .phonon ? "lastPhononVoice" : "lastKokoroVoice"
    }

    static func speedKey(for kind: SpeechEngineKind) -> String {
        kind == .phonon ? "lastPhononSpeed" : "lastKokoroSpeed"
    }

    static let defaultSpeed = 1.0

    static func defaultVoice(for kind: SpeechEngineKind) -> String {
        kind == .phonon ? defaultPhonon : defaultKokoro
    }

    /// What switching to `kind` sets: the engine's last voice, or its default one, when `available` has it,
    /// otherwise the first available voice, with the engine's last speed. Kokoro keeps its voice while its list is
    /// still loading. Nil when there is no voice to switch to.
    static func switchTo(
        _ kind: SpeechEngineKind, available: [VoiceInfo], defaults: UserDefaults = .standard
    ) -> (voice: String, speed: Double)? {
        let remembered = defaults.string(forKey: key(for: kind)) ?? defaultVoice(for: kind)
        let voice: String
        if available.contains(where: { $0.id == remembered }) || (kind == .kokoro && available.isEmpty) {
            voice = remembered
        } else if let first = available.first {
            voice = first.id
        } else {
            return nil
        }
        let speed = defaults.object(forKey: speedKey(for: kind)) as? Double ?? defaultSpeed
        return (voice, speed)
    }
}

/// The engine, voice and speed pickers. They show the caller's settings and report the user's choice; nothing is
/// changed or remembered here. A stored voice that is not in the list is shown as unavailable and kept.
struct SpeechSettings: View {
    let voice: String
    let speed: Double
    let footer: String
    /// Loads the chosen engine while the settings are open, for a screen that generates right after.
    var loadsEngine = true
    let change: (_ voice: String, _ speed: Double) -> Void

    @ObservedObject private var tts = TTSService.shared
    /// The speed shown while the slider is dragged, not yet the user's choice.
    @State private var draftSpeed: Double?
    @State private var isDraggingSpeed = false

    private var engine: SpeechEngineKind { SpeechEngineKind(voiceID: voice) }

    /// A build without a Phonon manifest has no Phonon voices. A stored Phonon voice can still be left there.
    private var offersEngines: Bool { !tts.engines.phononVoices.isEmpty || engine == .phonon }

    var body: some View {
        Group {
            Section("Voice") {
                if offersEngines {
                    Picker("Engine", selection: Binding(get: { engine }, set: { switchEngine(to: $0) })) {
                        ForEach(SpeechEngineKind.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                Picker("Select Voice", selection: Binding(get: { voice }, set: { change($0, speed) })) {
                    ForEach(BookVoiceChoices.options(stored: voice, available: tts.engines.voices(for: engine))) {
                        option in
                        Text(option.label).tag(option.id)
                    }
                }
                .pickerStyle(.menu)
                if engine == .kokoro && !tts.engines.isInstalled(.kokoro) {
                    ModelDownloadRow(modelID: "kokoro", title: "Kokoro")
                }
                if engine == .phonon && !tts.engines.isInstalled(.phonon) {
                    ModelDownloadRow(modelID: PhononVoices.packID, title: "Phonon")
                }
                if loadsEngine && tts.engines.isLoading(voice: voice) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Preparing voices…")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }
            }

            // A drag is one choice, made when it ends: each step would otherwise be a change to save, sync and speak
            // with. A change made without a drag (the keyboard, VoiceOver) is taken at once. Phonon's rate has its own
            // measured steps.
            AudioSpeedSection(
                speed: Binding(
                    get: { draftSpeed ?? speed },
                    set: { if isDraggingSpeed { draftSpeed = $0 } else { change(voice, $0) } }),
                speeds: engine == .phonon ? PhononSpeed.steps.map(\.speed) : AudioSpeedSection.continuousSpeeds,
                footer: footer,
                onEditingChanged: { editing in
                    isDraggingSpeed = editing
                    guard !editing, let speed = draftSpeed else { return }
                    draftSpeed = nil
                    change(voice, speed)
                })
        }
        // Runs again when a download finishes, which loads that engine.
        .task(id: "\(engine.rawValue) \(tts.engines.isInstalled(.kokoro)) \(tts.engines.isInstalled(.phonon))") {
            if loadsEngine { await tts.engines.prepare(engine: engine) }
        }
        // Whatever the settings loaded is freed a minute later unless a generation starts.
        .onDisappear { if loadsEngine { tts.engines.scheduleIdleUnload() } }
    }

    /// The engine's last or default voice and its last speed: the old engine's speed may be a step the new one does
    /// not have. Without a voice to switch to nothing changes.
    private func switchEngine(to kind: SpeechEngineKind) {
        guard kind != engine, let choice = RememberedSpeech.switchTo(kind, available: tts.engines.voices(for: kind))
        else { return }
        change(choice.voice, choice.speed)
    }
}

/// The app's voice and speed, in the settings and in the reader of an entry outside books.
struct AppVoiceSettings: View {
    @AppStorage(RememberedSpeech.voiceKey) private var voice = RememberedSpeech.initialVoice
    @AppStorage(RememberedSpeech.speedKey) private var speed = RememberedSpeech.defaultSpeed

    var body: some View {
        SpeechSettings(
            voice: voice, speed: speed,
            footer: "Used for all entries outside books. New books start with it and then keep their own.",
            loadsEngine: false
        ) { BookSpeechSettings.select(voice: $0, speed: $1) }
    }
}

enum AlignmentPreferences {
    enum Key {
        static let codec = "alignment.codec"
        static let aac = "alignment.aacKbps"
        static let opus = "alignment.opusKbps"
        static let stereo = "alignment.stereo"
    }

    static func current(in defaults: UserDefaults = .standard) -> AlignmentEncoding {
        let codec = AlignmentEncoding.Codec(rawValue: defaults.string(forKey: Key.codec) ?? "") ?? .aac
        return AlignmentEncoding(
            codec: codec, kbps: defaults.integer(forKey: codec == .aac ? Key.aac : Key.opus),
            stereo: defaults.bool(forKey: Key.stereo))
    }
}

private struct AlignmentEncodingSettings: View {
    private typealias Key = AlignmentPreferences.Key
    @AppStorage(Key.codec) private var codec = AlignmentEncoding.Codec.aac
    @AppStorage(Key.aac) private var aac = AlignmentEncoding.Codec.aac.defaultBitrate
    @AppStorage(Key.opus) private var opus = AlignmentEncoding.Codec.opus.defaultBitrate
    @AppStorage(Key.stereo) private var stereo = false

    var body: some View {
        let bitrate = codec == .aac ? $aac : $opus
        Section {
            Picker("Codec", selection: $codec) {
                ForEach(AlignmentEncoding.Codec.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Picker("Bitrate", selection: bitrate) {
                ForEach(codec.bitrates, id: \.self) { Text("\($0) kbps").tag($0) }
            }
            Toggle("Stereo", isOn: $stereo)
            LabeledContent("Estimated size", value: "\(Int((Double(bitrate.wrappedValue) * 0.45).rounded())) MB/h")
        } footer: {
            Text(
                "Applies to new alignments across all books and entries. Existing audio and generated speech stay unchanged."
            )
        }
        .pickerStyle(.menu)
    }
}

struct AudioSettingsForm: View {
    let folder: Folder?
    @State private var encoding = false
    @State private var saveError: String?

    var body: some View {
        Form {
            Picker("Audio Settings", selection: $encoding) {
                Text("Voice").tag(false)
                Text("Encoding").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if encoding {
                AlignmentEncodingSettings()
            } else if let folder, folder.kind == .book {
                BookVoiceSection(folder: folder, loadsEngine: false) { saveError = $0 }
            } else {
                AppVoiceSettings()
            }
        }
        #if os(macOS)
            .formStyle(.grouped)
        #endif
        .navigationTitle("Audio Settings")
        .inlineTitle()
        .alert(
            "Audio Settings",
            isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
    }
}

struct AudioSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let folder: Folder?

    var body: some View {
        NavigationStack {
            AudioSettingsForm(folder: folder)
                #if os(macOS)
                    .frame(width: 480, height: 430)
                #endif
                .toolbar {
                    ToolbarItem(placement: dialogConfirmationPlacement) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        .presentationDetents([.medium, .large])
    }
}

struct SpeechProgress: View {
    @ObservedObject private var ttsService = TTSService.shared
    /// The entry the view is shown for: while its request waits for another job, it says so.
    var entryID: UUID? = nil

    private var waitingReason: String? {
        guard let entryID, ttsService.generatingEntryID != entryID else { return nil }
        switch SpeechWork.shared.status(of: entryID) {
        case .waiting?: return "Waiting for other audio"
        case .blocked(let reason)?: return reason
        case .running?, nil: return nil
        }
    }

    var body: some View {
        if let waitingReason {
            Label(waitingReason, systemImage: "hourglass")
                .font(.footnote)
                .foregroundColor(.secondary)
        } else {
            AudioProgress(
                stage: ttsService.progress == 0 ? "Preparing audio…" : stage,
                progress: Double(ttsService.progress),
                remaining: ttsService.estimatedTimeRemaining)
        }
    }

    private var stage: String { ttsService.progress >= 0.9 ? "Encoding audio" : "Generating audio" }
}

struct AudioProgress: View {
    let stage: String
    let progress: Double
    var remaining: TimeInterval? = nil
    var stagePercent: Int?
    var showsOverallPercent = true

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(stage, systemImage: "waveform")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                if let stagePercent {
                    Text("\(stagePercent)%")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let eta = remaining {
                    Text("\(formatTime(eta)) left")
                        .font(.footnote.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                if showsOverallPercent {
                    if remaining != nil {
                        Text("•")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Text("\(Int(progress * 100))%")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            ProgressView(value: progress)
                .progressViewStyle(.linear)
                .tint(.accentColor)
        }
        .frame(maxWidth: .infinity)
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: seconds) ?? ""
    }

}

extension AudioProgress {
    init(work: WorkProgress) {
        self.init(
            stage: work.stage, progress: work.fraction, remaining: work.remaining,
            stagePercent: work.stagePercent, showsOverallPercent: false)
    }
}
