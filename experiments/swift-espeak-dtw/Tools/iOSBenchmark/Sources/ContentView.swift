import AVFoundation
import KoroAlignment
import SwiftUI
import UniformTypeIdentifiers

@testable import ForcedAlignment
@testable import ForcedAlignmentESpeak

/// A word of `tokens.json`.
private struct Token: Encodable {
    let word: String
    let nsRange: [Int]
    let startTime: Double
    let endTime: Double

    init(word: String, range: NSRange, start: Double, end: Double) {
        self.word = word
        nsRange = [range.location, range.length]
        startTime = start
        endTime = end
    }

    init(_ word: AlignedWord) {
        self.init(word: word.text, range: word.range, start: word.start, end: word.end)
    }
}

/// When each step of a run began.
private final class Steps: @unchecked Sendable {
    private let lock = NSLock()
    private var starts: [(step: BookProgress, date: Date)] = []
    func note(_ step: BookProgress) { lock.withLock { starts.append((step, Date())) } }
    func start(of step: BookProgress) -> Date? { lock.withLock { starts.first { $0.step == step }?.date } }
}

struct ContentView: View {
    @State private var selectedFiles: [URL] = []
    @State private var status =
        "Choose source audio + transcript for a full cycle, or all four files for alignment-only."
    @State private var log = ""
    @State private var showingImporter = false
    @State private var isRunning = false

    private var sourceAudio: URL? {
        selectedFiles.first {
            ["mp3", "m4a", "aac", "wav"].contains($0.pathExtension.lowercased())
                && $0.lastPathComponent.lowercased() != "reference.wav"
        }
    }
    private var referenceAudio: URL? {
        selectedFiles.first { $0.lastPathComponent.lowercased() == "reference.wav" }
    }
    private var transcript: URL? {
        selectedFiles.first { $0.pathExtension.lowercased() == "txt" }
    }
    private var marks: URL? {
        selectedFiles.first { $0.pathExtension.lowercased() == "tsv" }
    }
    private var ready: Bool { sourceAudio != nil && referenceAudio != nil && transcript != nil && marks != nil }

    var body: some View {
        NavigationView {
            List {
                Section("Input files") {
                    Button("Choose files from Files…") { showingImporter = true }
                    fileRow("Source audio", url: sourceAudio)
                    fileRow("Reference WAV", url: referenceAudio)
                    fileRow("Transcript", url: transcript)
                    fileRow("Word + phoneme marks", url: marks)
                }

                Section("Actions") {
                    Button("Probe source decoder") { runDecoderProbe() }
                        .disabled(sourceAudio == nil || isRunning)
                    Button(isRunning ? "Synthesis + alignment running…" : "Synthesize eSpeak-NG + align") {
                        runFullCycle()
                    }
                    .disabled(sourceAudio == nil || transcript == nil || isRunning)
                    Button(isRunning ? "Alignment running…" : "Run full alignment") { runAlignment() }
                        .disabled(!ready || isRunning)
                }

                Section("Status") {
                    Text(status).font(.subheadline).textSelection(.enabled)
                    Text(log.isEmpty ? "Progress and results will appear here." : log)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            .navigationTitle("Alignment Bench")
            .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) {
                result in
                importFiles(result)
            }
            .onAppear(perform: loadFixtureFromDocumentsIfPresent)
        }
    }

    @ViewBuilder
    private func fileRow(_ title: String, url: URL?) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 12)
            Text(url?.lastPathComponent ?? "Not selected")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
        .font(.footnote)
    }

    private func importFiles(_ result: Result<[URL], Error>) {
        do {
            let urls = try result.get()
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
                "AlignmentBench-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            selectedFiles = try urls.map { url in
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let destination = folder.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.copyItem(at: url, to: destination)
                return destination
            }
            status = ready ? "All four inputs loaded." : "Loaded files; choose the missing inputs."
            log = selectedFiles.map(\.lastPathComponent).joined(separator: "\n")
        } catch {
            status = "Import failed: \(error.localizedDescription)"
        }
    }

    private func loadFixtureFromDocumentsIfPresent() {
        let stagedFiles = FileManager.default.temporaryDirectory
        let sourceMP3 = stagedFiles.appendingPathComponent("source.mp3")
        let sourceM4A = stagedFiles.appendingPathComponent("source.m4a")
        let sourceURL = FileManager.default.fileExists(atPath: sourceM4A.path) ? sourceM4A : sourceMP3
        let transcriptURL = stagedFiles.appendingPathComponent("transcript.txt")
        guard FileManager.default.fileExists(atPath: sourceURL.path),
            FileManager.default.fileExists(atPath: transcriptURL.path)
        else { return }
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--run-full-cycle") {
            selectedFiles = [sourceURL, transcriptURL]
            status = "Preloaded source and transcript for full-cycle benchmark."
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { runFullCycle() }
            return
        }

        let urls = [
            sourceURL, stagedFiles.appendingPathComponent("reference.wav"),
            transcriptURL, stagedFiles.appendingPathComponent("marks.tsv"),
        ]
        guard urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else { return }
        selectedFiles = urls
        status = "Preloaded fixture found in temporary folder."
        if arguments.contains("--probe-source") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { runDecoderProbe() }
        } else if arguments.contains("--run-benchmark") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { runAlignment() }
        }
    }

    private func runDecoderProbe() {
        guard let sourceAudio else { return }
        isRunning = true
        status = "Probing AVAudioFile and AVAssetReader…"
        log = ""
        let reportURL = FileManager.default.temporaryDirectory.appendingPathComponent("decoder-probe.txt")
        try? FileManager.default.removeItem(at: reportURL)
        Task.detached(priority: .userInitiated) {
            let report = await AudioDecodeProbe.run(sourceAudio)
            print(report)
            try? report.write(to: reportURL, atomically: true, encoding: .utf8)
            await MainActor.run {
                log = report
                status = "Decoder probe finished."
                isRunning = false
            }
        }
    }

    private func runAlignment() {
        guard let sourceAudio, let referenceAudio, let transcript, let marks else { return }
        runAlignment(
            sourceAudio: sourceAudio, referenceAudio: referenceAudio,
            transcript: transcript, marks: marks, synthesisSeconds: nil)
    }

    private func runFullCycle() {
        guard let sourceAudio, let transcript else { return }
        let tempo = Self.launchDoubleArgument("--atempo", default: 1)
        guard tempo.isFinite, (0.5...2).contains(tempo) else {
            status = "Tempo must be between 0.5 and 2.0."
            return
        }
        isRunning = true
        status = String(format: "Preparing M4A, synthesizing eSpeak-NG, then aligning at %.2f×…", tempo)
        log = ""
        let steps = Steps()
        let reportURL = FileManager.default.temporaryDirectory.appendingPathComponent("alignment-report.txt")
        try? FileManager.default.removeItem(at: reportURL)
        Task.detached(priority: .userInitiated) {
            let began = Date()
            do {
                let rawText = try AlignmentTranscript.decode(Data(contentsOf: transcript))
                let preparedTranscript = try AlignmentTranscript.prepare(markdown: rawText)
                let outputFolder = FileManager.default.temporaryDirectory
                    .appendingPathComponent("KoroBook-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
                let run = try await BookAlignment.run(
                    source: sourceAudio, transcript: preparedTranscript, directory: outputFolder, tempo: tempo
                ) { steps.note($0) }
                let alignmentEnd = Date()
                let synthesisStart = steps.start(of: .alignment(.synthesizingReference)) ?? alignmentEnd
                let alignmentStart = steps.start(of: .alignment(.analyzingReference)) ?? alignmentEnd
                let audioPreparationSeconds = synthesisStart.timeIntervalSince(began)
                let synthesisSeconds = alignmentStart.timeIntervalSince(synthesisStart)
                let alignmentSeconds = alignmentEnd.timeIntervalSince(alignmentStart)
                let estimated = run.words.count(where: \.isEstimated)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(run.words.map(Token.init)).write(
                    to: outputFolder.appendingPathComponent("tokens.json"))
                try preparedTranscript.displayMarkdown.write(
                    to: outputFolder.appendingPathComponent("body.txt"), atomically: true, encoding: .utf8)
                let title = preparedTranscript.title ?? sourceAudio.deletingPathExtension().lastPathComponent
                let manifest: [String: Any] = [
                    "version": 1,
                    "title": title,
                    "audio_filename": "audio.m4a",
                    "text_filename": "body.txt",
                    "tokens_filename": "tokens.json",
                ]
                let manifestData = try JSONSerialization.data(
                    withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
                try manifestData.write(to: outputFolder.appendingPathComponent("manifest.json"))
                let archiveName = title.components(separatedBy: CharacterSet.alphanumerics.inverted)
                    .filter { !$0.isEmpty }.joined(separator: "_")
                let archiveURL = outputFolder.deletingLastPathComponent()
                    .appendingPathComponent(
                        "\(archiveName.isEmpty ? "KoroBook" : archiveName)-\(UUID().uuidString.prefix(8)).zip")
                try SAFBookArchive.create(from: outputFolder, to: archiveURL)
                try? FileManager.default.removeItem(at: outputFolder)
                let elapsed = Date().timeIntervalSince(began)
                let peakMiB = Self.peakResidentMiB()
                print(
                    String(
                        format:
                            "[bench] synthesis: %.2f s, alignment: %.2f s, total: %.2f s, process peak RSS: %.1f MiB",
                        synthesisSeconds, alignmentSeconds, elapsed, peakMiB))
                print("[output] \(archiveURL.path)")
                let summary = String(
                    format:
                        "words: %d\ninterpolated: %d\ntempo: %.3f\naudio preparation seconds: %.2f\nsynthesis seconds: %.2f\nalignment seconds: %.2f\ntotal seconds: %.2f\nprocess peak RSS MiB: %.1f\nbook archive: %@\n",
                    run.words.count, estimated, tempo,
                    audioPreparationSeconds, synthesisSeconds, alignmentSeconds,
                    elapsed, peakMiB, archiveURL.lastPathComponent)
                try summary.write(to: reportURL, atomically: true, encoding: .utf8)
                await MainActor.run {
                    log += String(format: "\n[done] words: %d, interpolated: %d\n", run.words.count, estimated)
                    log += String(
                        format:
                            "[bench] audio prep: %.2f s, synthesis: %.2f s, alignment: %.2f s, total: %.2f s, peak RSS: %.1f MiB\n[book ZIP] %@",
                        audioPreparationSeconds, synthesisSeconds, alignmentSeconds, elapsed, peakMiB, archiveURL.path)
                    status = "Koro book ZIP created in the app's temporary folder."
                    isRunning = false
                }
            } catch {
                try? error.localizedDescription.write(to: reportURL, atomically: true, encoding: .utf8)
                await MainActor.run {
                    log += "\n[error] \(error.localizedDescription)"
                    status = "Synthesis or alignment failed."
                    isRunning = false
                }
            }
        }
    }

    private func runAlignment(
        sourceAudio: URL, referenceAudio: URL, transcript: URL,
        marks: URL, synthesisSeconds: Double?
    ) {
        isRunning = true
        status = "Running checkpointed multipass alignment…"
        log = ""
        let progress: AlignmentEventHandler = { event in
            guard case .diagnostic(let message) = event else { return }
            print(message)
            DispatchQueue.main.async { log += message + "\n" }
        }
        let reportURL = FileManager.default.temporaryDirectory.appendingPathComponent("alignment-report.txt")
        try? FileManager.default.removeItem(at: reportURL)
        Task.detached(priority: .userInitiated) {
            let began = Date()
            do {
                let text = try AlignmentTranscript.decode(Data(contentsOf: transcript))
                let parsedMarks = try ESpeakSynthesizer.parseEvents(
                    String(contentsOf: marks, encoding: .utf8), speechText: text)
                let result = try PreparedAlignment(
                    sourceAudioURL: sourceAudio, referenceAudioURL: referenceAudio, text: AlignmentText(text),
                    wordMarks: parsedMarks.words, phonemeMarks: parsedMarks.phonemes, progress: progress
                ).align(progress: progress)
                let output = FileManager.default.temporaryDirectory
                    .appendingPathComponent("alignment-\(Int(Date().timeIntervalSince1970)).json")
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(
                    result.tokens.map {
                        Token(word: $0.word, range: $0.range, start: $0.startTime, end: $0.endTime)
                    }
                ).write(to: output)
                let elapsed = Date().timeIntervalSince(began)
                let peakMiB = Self.peakResidentMiB()
                print(String(format: "[bench] elapsed: %.2f s, process peak RSS: %.1f MiB", elapsed, peakMiB))
                print("[output] \(output.path)")
                let synthesisLine = synthesisSeconds.map { String(format: "synthesis seconds: %.2f\n", $0) } ?? ""
                let summary = String(
                    format:
                        "words: %d\ninterpolated: %d\nphoneme ends: %d\nelapsed seconds: %.2f\nprocess peak RSS MiB: %.1f\noutput: %@\n",
                    result.tokens.count, result.interpolatedWordIndices.count,
                    result.phonemeEndWordCount, elapsed, peakMiB, output.lastPathComponent)
                try (synthesisLine + summary).write(to: reportURL, atomically: true, encoding: .utf8)
                await MainActor.run {
                    log +=
                        "\n[done] words: \(result.tokens.count), interpolated: \(result.interpolatedWordIndices.count), phoneme ends: \(result.phonemeEndWordCount)\n"
                    log += String(
                        format: "[bench] elapsed: %.2f s, process peak RSS: %.1f MiB\n[output] %@", elapsed, peakMiB,
                        output.path)
                    status = "Alignment complete. JSON saved in the app's temporary folder."
                    isRunning = false
                }
            } catch {
                try? error.localizedDescription.write(to: reportURL, atomically: true, encoding: .utf8)
                await MainActor.run {
                    log += "\n[error] \(error.localizedDescription)"
                    status = "Alignment failed."
                    isRunning = false
                }
            }
        }
    }

    private static func launchDoubleArgument(_ name: String, default defaultValue: Double) -> Double {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: name),
            arguments.indices.contains(index + 1),
            let value = Double(arguments[index + 1])
        else { return defaultValue }
        return value
    }

    private nonisolated static func peakResidentMiB() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return .nan }
        return Double(usage.ru_maxrss) / 1_048_576
    }
}
