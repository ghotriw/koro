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

struct SpeechSettings: View {
    @ObservedObject private var ttsService = TTSService.shared
    @Binding var selectedVoice: String
    @Binding var selectedSpeed: Double
    @AppStorage("ttsBaseChunkSize") private var ttsBaseChunkSize: Int = 300
    @AppStorage("mlxMemoryLimit") private var mlxMemoryLimit: Int = 900
    @AppStorage("mlxCacheLimit") private var mlxCacheLimit: Int = 50

    private var chunkEffectiveLabel: String {
        let raw = Int(Double(ttsBaseChunkSize) * selectedSpeed)
        let effectiveChars = min(500, max(50, raw))
        let estTokens = Int(Double(effectiveChars) / 1.2)
        return "Effective: ~\(effectiveChars) chars / ~\(estTokens) phoneme tokens\n(goldilocks 100-200, max 510)"
    }

    var body: some View {
        Group {
            Section("Voice") {
                Picker("Select Voice", selection: $selectedVoice) {
                    if ttsService.availableVoices.isEmpty {
                        Text("Loading voices…").tag("af_heart")
                    } else {
                        ForEach(ttsService.availableVoices) { voice in
                            Text(voice.displayName).tag(voice.id)
                        }
                    }
                }
                .pickerStyle(.menu)
            }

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
        .task { await ttsService.prepareEngine() }
        .onChange(of: ttsService.availableVoices, initial: true) { _, voices in
            if let first = voices.first, !voices.contains(where: { $0.id == selectedVoice }) {
                selectedVoice = first.id
            }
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
