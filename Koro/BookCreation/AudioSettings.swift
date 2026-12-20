import SwiftUI

/// The speed of the saved audio, chosen from `speeds`. A saved speed between them shows and
/// applies as the nearest one.
struct AudioSpeedSection: View {
    /// 0.5× to 2× in steps of 0.05.
    static let continuousSpeeds = (10...40).map { Double($0) / 20 }

    @Binding var speed: Double
    var speeds = Self.continuousSpeeds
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
            Text("This speed is applied to the saved audio.")
        }
    }
}

/// The voice and speed each engine starts with and remembers. `SpeechSettings` and the book's audio screen both
/// resolve an engine switch here, so they end on the same voice and speed.
nonisolated enum RememberedSpeech {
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
        _ kind: SpeechEngineKind, available: [TTSService.VoiceInfo], defaults: UserDefaults = .standard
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

struct SpeechSettings: View {
    @ObservedObject private var ttsService = TTSService.shared
    @Binding var selectedVoice: String
    @Binding var selectedSpeed: Double
    @AppStorage(RememberedSpeech.key(for: .kokoro)) private var lastKokoroVoice = RememberedSpeech.defaultKokoro
    @AppStorage(RememberedSpeech.key(for: .phonon)) private var lastPhononVoice = RememberedSpeech.defaultPhonon
    @AppStorage(RememberedSpeech.speedKey(for: .kokoro)) private var lastKokoroSpeed = RememberedSpeech.defaultSpeed
    @AppStorage(RememberedSpeech.speedKey(for: .phonon)) private var lastPhononSpeed = RememberedSpeech.defaultSpeed

    private var engine: SpeechEngineKind { SpeechEngineKind(voiceID: selectedVoice) }

    /// A build without a Phonon manifest has no Phonon voices, and Kokoro is the only engine.
    private var hasPhonon: Bool { !ttsService.phononVoices.isEmpty }

    /// Switching engines picks that engine's last voice, or its first one, and its last speed.
    private var engineSelection: Binding<SpeechEngineKind> {
        Binding(
            get: { engine },
            set: { kind in
                guard kind != engine else { return }
                guard let choice = RememberedSpeech.switchTo(kind, available: ttsService.voices(for: kind)) else {
                    return  // No voice to switch to: leave the voice and the speed as they are.
                }
                selectedSpeed = choice.speed
                selectedVoice = choice.voice
            })
    }

    var body: some View {
        Group {
            Section("Voice") {
                if hasPhonon {
                    Picker("Engine", selection: engineSelection) {
                        ForEach(SpeechEngineKind.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }

                Picker("Select Voice", selection: $selectedVoice) {
                    let voices = ttsService.voices(for: engine)
                    if voices.isEmpty {
                        Text("Loading voices…").tag(selectedVoice)
                    } else {
                        ForEach(voices) { voice in
                            Text(voice.displayName).tag(voice.id)
                        }
                    }
                }
                .pickerStyle(.menu)

                if engine == .kokoro && !ttsService.isKokoroInstalled {
                    ModelDownloadRow(modelID: "kokoro", title: "Kokoro")
                }

                if engine == .phonon && !ttsService.isPhononInstalled {
                    ModelDownloadRow(modelID: PhononVoices.packID, title: "Phonon")
                }

                if ttsService.isLoading(voice: selectedVoice) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Preparing voices…")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }
            }

            // Phonon's rate has its own measured steps.
            AudioSpeedSection(
                speed: $selectedSpeed,
                speeds: engine == .phonon ? PhononSpeed.steps.map(\.speed) : AudioSpeedSection.continuousSpeeds)
        }
        // Runs again when a download finishes, which loads that engine.
        .task(id: "\(engine.rawValue) \(ttsService.isKokoroInstalled) \(ttsService.isPhononInstalled)") {
            await ttsService.prepare(engine: engine)
        }
        // Whatever the settings loaded is freed a minute later unless a generation starts.
        .onDisappear { ttsService.scheduleIdleUnload() }
        .onChange(of: ttsService.availableVoices, initial: true) { _, _ in keepSelectedVoiceAvailable() }
        .onChange(of: selectedSpeed, initial: true) { _, speed in
            if engine == .phonon { lastPhononSpeed = speed } else { lastKokoroSpeed = speed }
        }
        .onChange(of: selectedVoice, initial: true) { _, voice in
            keepSelectedVoiceAvailable()
            if SpeechEngineKind(voiceID: voice) == .phonon { lastPhononVoice = voice } else { lastKokoroVoice = voice }
        }
    }

    /// A saved voice the engine no longer has falls back to the engine's first voice, and a saved
    /// Phonon voice to the last Kokoro one when this build has no Phonon manifest.
    private func keepSelectedVoiceAvailable() {
        if engine == .phonon && !hasPhonon {
            selectedSpeed = lastKokoroSpeed
            selectedVoice = lastKokoroVoice
            return
        }
        let voices = ttsService.voices(for: engine)
        if let first = voices.first, !voices.contains(where: { $0.id == selectedVoice }) {
            selectedVoice = first.id
        }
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
