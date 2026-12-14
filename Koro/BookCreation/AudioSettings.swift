import SwiftUI
import MLX

struct AudioSpeedSection: View {
    @Binding var speed: Double

    var body: some View {
        Section {
            Slider(value: $speed, in: 0.5...2, step: 0.05) {
                Text("Audio speed")
            }
        } header: {
            Text("Audio speed: \(speed, format: .number.precision(.fractionLength(1...2)))×")
        } footer: {
            Text("This speed is applied to the saved audio.")
        }
    }
}

/// Phonon's speaking rate, in the steps `PhononSpeed` measured. A saved speed between steps
/// shows and speaks as the nearest one.
struct PhononSpeedSection: View {
    @Binding var speed: Double

    private var step: Binding<Double> {
        Binding(get: { Double(PhononSpeed.step(nearest: speed)) },
                set: { speed = PhononSpeed.steps[Int($0.rounded())].speed })
    }

    var body: some View {
        let current = PhononSpeed.steps[PhononSpeed.step(nearest: speed)].speed
        Section {
            Slider(value: step, in: 0...Double(PhononSpeed.steps.count - 1), step: 1) {
                Text("Audio speed")
            }
        } header: {
            Text("Audio speed: \(current, format: .number.precision(.fractionLength(0...2)))×")
        } footer: {
            Text("Phonon changes its pace within a narrow range. For more, use the player's playback speed.")
        }
    }
}

struct SpeechSettings: View {
    @ObservedObject private var ttsService = TTSService.shared
    @Binding var selectedVoice: String
    @Binding var selectedSpeed: Double
    @AppStorage("ttsBaseChunkSize") private var ttsBaseChunkSize: Int = 300
    @AppStorage("mlxMemoryLimit") private var mlxMemoryLimit: Int = 900
    @AppStorage("mlxCacheLimit") private var mlxCacheLimit: Int = 50
    @AppStorage("lastKokoroVoice") private var lastKokoroVoice = "af_heart"
    @AppStorage("lastPhononVoice") private var lastPhononVoice = ""
    @AppStorage("lastKokoroSpeed") private var lastKokoroSpeed = 1.0
    @AppStorage("lastPhononSpeed") private var lastPhononSpeed = 1.0

    private var engine: SpeechEngineKind { SpeechEngineKind(voiceID: selectedVoice) }

    /// Without an exported Phonon bundle there are no Phonon voices, and Kokoro is the only engine.
    private var hasPhonon: Bool { !ttsService.phononVoices.isEmpty }

    /// Switching engines picks that engine's last voice, or its first one, and its last speed.
    private var engineSelection: Binding<SpeechEngineKind> {
        Binding(get: { engine }, set: { kind in
            guard kind != engine else { return }
            let voices = ttsService.voices(for: kind)
            let remembered = kind == .phonon ? lastPhononVoice : lastKokoroVoice
            let voice: String
            if voices.contains(where: { $0.id == remembered }) || (kind == .kokoro && voices.isEmpty) {
                voice = remembered
            } else if let first = voices.first {
                voice = first.id
            } else {
                return  // No voice to switch to: leave the voice and the speed as they are.
            }
            selectedSpeed = kind == .phonon ? lastPhononSpeed : lastKokoroSpeed
            selectedVoice = voice
        })
    }

    private var chunkEffectiveLabel: String {
        let raw = Int(Double(ttsBaseChunkSize) * selectedSpeed)
        let effectiveChars = min(500, max(50, raw))
        let estTokens = Int(Double(effectiveChars) / 1.2)
        return "Effective: ~\(effectiveChars) chars / ~\(estTokens) phoneme tokens\n(goldilocks 100-200, max 510)"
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

                if engine == .phonon && ttsService.isPreparingPhonon {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Preparing Phonon voices…")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }
            }

            // Phonon's rate has its own measured steps, and the advanced settings tune Kokoro only.
            if engine == .phonon {
                PhononSpeedSection(speed: $selectedSpeed)
            } else {
                AudioSpeedSection(speed: $selectedSpeed)
                Section {
                    DisclosureGroup("Advanced") {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Base Chunk Size")
                                Spacer()
                                Text("\(ttsBaseChunkSize) chars").foregroundColor(.secondary)
                            }
                            Slider(value: Binding(get: { Double(ttsBaseChunkSize) },
                                                  set: { ttsBaseChunkSize = Int($0) }),
                                   in: 100...500, step: 10)
                            Text(chunkEffectiveLabel)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        VStack(alignment: .leading) {
                            HStack {
                                Text("GPU Memory")
                                Spacer()
                                Text("\(mlxMemoryLimit) MB").foregroundColor(.secondary)
                            }
                            Slider(value: Binding(get: { Double(mlxMemoryLimit) },
                                                  set: {
                                                      mlxMemoryLimit = Int($0)
                                                      GPU.set(memoryLimit: mlxMemoryLimit * 1024 * 1024)
                                                  }),
                                   in: 200...4000, step: 100)
                        }
                        VStack(alignment: .leading) {
                            HStack {
                                Text("GPU Cache")
                                Spacer()
                                Text("\(mlxCacheLimit) MB").foregroundColor(.secondary)
                            }
                            Slider(value: Binding(get: { Double(mlxCacheLimit) },
                                                  set: {
                                                      mlxCacheLimit = Int($0)
                                                      GPU.set(cacheLimit: mlxCacheLimit * 1024 * 1024)
                                                  }),
                                   in: 10...500, step: 10)
                        }
                        Button("Reset to Defaults") {
                            ttsBaseChunkSize = 300
                            mlxMemoryLimit = 900
                            mlxCacheLimit = 50
                            GPU.set(memoryLimit: 900 * 1024 * 1024)
                            GPU.set(cacheLimit: 50 * 1024 * 1024)
                        }
                        .foregroundColor(.red)
                    }
                }
            }
        }
        .task(id: engine) { await ttsService.prepare(engine: engine) }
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
    /// Phonon voice to the last Kokoro one when this build has no Phonon bundle.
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

    var body: some View {
        AudioProgress(stage: "Generating audio", progress: Double(ttsService.progress),
                      remaining: ttsService.estimatedTimeRemaining)
    }
}

struct AudioProgress: View {
    let stage: String
    let progress: Double
    var remaining: TimeInterval? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(stage, systemImage: "waveform")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                Spacer()
                if let eta = remaining {
                    Text("\(formatTime(eta)) left")
                        .font(.footnote.monospacedDigit())
                        .foregroundColor(.secondary)
                    Text("•")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Text("\(Int(progress * 100))%")
                    .font(.footnote.monospacedDigit())
                    .foregroundColor(.secondary)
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
