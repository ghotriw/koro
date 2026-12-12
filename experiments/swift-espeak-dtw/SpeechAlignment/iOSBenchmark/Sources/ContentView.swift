import AVFoundation
import eSpeakNGLib
import SpeechAlignmentCore
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var selectedFiles: [URL] = []
    @State private var status = "Choose source audio + transcript for a full cycle, or all four files for alignment-only."
    @State private var log = ""
    @State private var showingImporter = false
    @State private var isRunning = false

    private var sourceAudio: URL? {
        selectedFiles.first { ["mp3", "m4a", "aac", "wav"].contains($0.pathExtension.lowercased()) && $0.lastPathComponent.lowercased() != "reference.wav" }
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
            .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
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
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AlignmentBench-\(UUID().uuidString)")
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
              FileManager.default.fileExists(atPath: transcriptURL.path) else { return }
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--run-full-cycle") {
            selectedFiles = [sourceURL, transcriptURL]
            status = "Preloaded source and transcript for full-cycle benchmark."
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { runFullCycle() }
            return
        }

        let urls = [sourceURL, stagedFiles.appendingPathComponent("reference.wav"),
                    transcriptURL, stagedFiles.appendingPathComponent("marks.tsv")]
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
            let report = AudioDecodeProbe.run(sourceAudio)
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
        runAlignment(sourceAudio: sourceAudio, referenceAudio: referenceAudio,
                     transcript: transcript, marks: marks, synthesisSeconds: nil)
    }

    private func runFullCycle() {
        guard let sourceAudio, let transcript else { return }
        let fineRadiusSeconds = Self.launchDoubleArgument(
            "--fine-radius-seconds", default: AlignmentOptions.defaultFineRadiusSeconds
        )
        guard fineRadiusSeconds.isFinite, fineRadiusSeconds > 0 else {
            status = "Fine radius must be a positive number of seconds."
            return
        }
        let tempo = Self.launchDoubleArgument("--atempo", default: 1)
        guard tempo.isFinite, (0.5...2).contains(tempo) else {
            status = "Tempo must be between 0.5 and 2.0."
            return
        }
        isRunning = true
        status = String(format: "Preparing M4A, synthesizing eSpeak-NG, then aligning at %.2f× with a ±%.1f s fine window…", tempo, fineRadiusSeconds)
        log = ""
        let progress: AlignmentProgressHandler = { message in
            print(message)
            DispatchQueue.main.async { log += message + "\n" }
        }
        let reportURL = FileManager.default.temporaryDirectory.appendingPathComponent("alignment-report.txt")
        try? FileManager.default.removeItem(at: reportURL)
        Task.detached(priority: .userInitiated) {
            let began = Date()
            do {
                let rawText = try String(contentsOf: transcript, encoding: .utf8)
                let preparedTranscript = try AlignmentTranscript.prepare(markdown: rawText)
                let outputFolder = FileManager.default.temporaryDirectory
                    .appendingPathComponent("KoroBook-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
                let referenceAudio = outputFolder.appendingPathComponent("reference.wav")
                let marks = outputFolder.appendingPathComponent("marks.tsv")
                let finalAudio = outputFolder.appendingPathComponent("audio.m4a")
                let alignmentAudio = outputFolder.appendingPathComponent("alignment-muted.m4a")
                let audioPreparationBegan = Date()
                try AlignmentAudioPreparation.prepare(
                    sourceURL: sourceAudio,
                    finalAudioURL: finalAudio,
                    alignmentAudioURL: preparedTranscript.ignoreRanges.isEmpty ? nil : alignmentAudio,
                    skipSeconds: preparedTranscript.skipSeconds,
                    tempo: tempo,
                    ignoreRanges: preparedTranscript.ignoreRanges
                )
                let audioPreparationSeconds = Date().timeIntervalSince(audioPreparationBegan)
                progress(String(format: "[audio] prepared AAC/M4A in %.2f s", audioPreparationSeconds))
                let synthesisBegan = Date()
                try Self.synthesizeReference(text: preparedTranscript.speechText, voice: "en-us",
                                             wavURL: referenceAudio, eventsURL: marks)
                let synthesisSeconds = Date().timeIntervalSince(synthesisBegan)
                await MainActor.run {
                    log += String(format: "[tts] eSpeak-NG synthesis: %.2f s\n", synthesisSeconds)
                    status = "Reference synthesized. Running alignment…"
                }
                let parsedMarks = try Self.parseMarks(at: marks)
                await MainActor.run {
                    log += "[tts] events: \(parsedMarks.words.count) words, \(parsedMarks.phonemes.count) phonemes\n"
                    log += String(format: "[dtw] fine radius: ±%.1f s\n", fineRadiusSeconds)
                }
                let alignmentBegan = Date()
                let alignmentSource = preparedTranscript.ignoreRanges.isEmpty ? finalAudio : alignmentAudio
                let alignmentOptions = AlignmentOptions(fineRadiusSeconds: fineRadiusSeconds)
                let result = try SpeechAlignment.align(
                    sourceAudioURL: alignmentSource,
                    referenceAudioURL: referenceAudio,
                    transcript: preparedTranscript,
                    wordMarks: parsedMarks.words,
                    phonemeMarks: parsedMarks.phonemes,
                    options: alignmentOptions,
                    applyTranscriptAudioDirectives: false,
                    progress: progress
                )
                let alignmentSeconds = Date().timeIntervalSince(alignmentBegan)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(result.tokens).write(to: outputFolder.appendingPathComponent("tokens.json"))
                try preparedTranscript.displayText.write(to: outputFolder.appendingPathComponent("body.txt"), atomically: true, encoding: .utf8)
                let title = preparedTranscript.title ?? sourceAudio.deletingPathExtension().lastPathComponent
                let manifest: [String: Any] = [
                    "version": 1,
                    "title": title,
                    "audio_filename": "audio.m4a",
                    "text_filename": "body.txt",
                    "tokens_filename": "tokens.json"
                ]
                let manifestData = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
                try manifestData.write(to: outputFolder.appendingPathComponent("manifest.json"))
                for intermediate in [referenceAudio, marks, alignmentAudio] {
                    try? FileManager.default.removeItem(at: intermediate)
                }
                let archiveName = title.components(separatedBy: CharacterSet.alphanumerics.inverted)
                    .filter { !$0.isEmpty }.joined(separator: "_")
                let archiveURL = outputFolder.deletingLastPathComponent()
                    .appendingPathComponent("\(archiveName.isEmpty ? "KoroBook" : archiveName)-\(UUID().uuidString.prefix(8)).zip")
                try SAFBookArchive.create(from: outputFolder, to: archiveURL)
                try? FileManager.default.removeItem(at: outputFolder)
                let elapsed = Date().timeIntervalSince(began)
                let peakMiB = Self.peakResidentMiB()
                print(String(format: "[bench] synthesis: %.2f s, alignment: %.2f s, total: %.2f s, process peak RSS: %.1f MiB",
                             synthesisSeconds, alignmentSeconds, elapsed, peakMiB))
                print("[output] \(archiveURL.path)")
                let summary = String(format: "words: %d\ninterpolated: %d\nphoneme ends: %d\neSpeak word events: %d\neSpeak phoneme events: %d\nfine radius seconds: %.1f\ntempo: %.3f\naudio preparation seconds: %.2f\nsynthesis seconds: %.2f\nalignment seconds: %.2f\ntotal seconds: %.2f\nprocess peak RSS MiB: %.1f\nbook archive: %@\n",
                                     result.tokens.count, result.interpolatedWordIndices.count,
                                     result.phonemeEndWordCount, parsedMarks.words.count,
                                     parsedMarks.phonemes.count, fineRadiusSeconds, tempo,
                                     audioPreparationSeconds, synthesisSeconds, alignmentSeconds,
                                     elapsed, peakMiB, archiveURL.lastPathComponent)
                try summary.write(to: reportURL, atomically: true, encoding: .utf8)
                await MainActor.run {
                    log += String(format: "\n[done] words: %d, interpolated: %d, phoneme ends: %d\n", result.tokens.count,
                                  result.interpolatedWordIndices.count, result.phonemeEndWordCount)
                    log += String(format: "[bench] audio prep: %.2f s, synthesis: %.2f s, alignment: %.2f s, total: %.2f s, peak RSS: %.1f MiB\n[book ZIP] %@",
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

    private func runAlignment(sourceAudio: URL, referenceAudio: URL, transcript: URL,
                              marks: URL, synthesisSeconds: Double?) {
        isRunning = true
        status = "Running checkpointed multipass alignment…"
        log = ""
        let progress: AlignmentProgressHandler = { message in
            print(message)
            DispatchQueue.main.async { log += message + "\n" }
        }
        let reportURL = FileManager.default.temporaryDirectory.appendingPathComponent("alignment-report.txt")
        try? FileManager.default.removeItem(at: reportURL)
        Task.detached(priority: .userInitiated) {
            let began = Date()
            do {
                let text = try String(contentsOf: transcript, encoding: .utf8)
                let parsedMarks = try Self.parseMarks(at: marks)
                let result = try SpeechAlignment.align(
                    sourceAudioURL: sourceAudio,
                    referenceAudioURL: referenceAudio,
                    transcript: text,
                    wordMarks: parsedMarks.words,
                    phonemeMarks: parsedMarks.phonemes,
                    progress: progress
                )
                let output = FileManager.default.temporaryDirectory
                    .appendingPathComponent("alignment-\(Int(Date().timeIntervalSince1970)).json")
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(result.tokens).write(to: output)
                let elapsed = Date().timeIntervalSince(began)
                let peakMiB = Self.peakResidentMiB()
                print(String(format: "[bench] elapsed: %.2f s, process peak RSS: %.1f MiB", elapsed, peakMiB))
                print("[output] \(output.path)")
                let synthesisLine = synthesisSeconds.map { String(format: "synthesis seconds: %.2f\n", $0) } ?? ""
                let summary = String(format: "words: %d\ninterpolated: %d\nphoneme ends: %d\nelapsed seconds: %.2f\nprocess peak RSS MiB: %.1f\noutput: %@\n",
                                     result.tokens.count, result.interpolatedWordIndices.count,
                                     result.phonemeEndWordCount, elapsed, peakMiB, output.lastPathComponent)
                try (synthesisLine + summary).write(to: reportURL, atomically: true, encoding: .utf8)
                await MainActor.run {
                    log += "\n[done] words: \(result.tokens.count), interpolated: \(result.interpolatedWordIndices.count), phoneme ends: \(result.phonemeEndWordCount)\n"
                    log += String(format: "[bench] elapsed: %.2f s, process peak RSS: %.1f MiB\n[output] %@", elapsed, peakMiB, output.path)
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

    private static func synthesizeReference(text: String, voice: String, wavURL: URL, eventsURL: URL) throws {
        _ = eSpeakNG.self
        guard let frameworkBundle = Bundle(identifier: "com.kokoro.espeakng"),
              let dataBundle = frameworkBundle.url(forResource: "espeak-ng-data", withExtension: "bundle") else {
            throw AlignmentError.invalidInput("eSpeak-NG data bundle was not found in the app")
        }

        var errorBuffer = [CChar](repeating: 0, count: 1024)
        let result = text.withCString { textPointer in
            voice.withCString { voicePointer in
                dataBundle.path.withCString { dataPath in
                    wavURL.path.withCString { wavPath in
                        eventsURL.path.withCString { eventsPath in
                            errorBuffer.withUnsafeMutableBufferPointer { buffer in
                                koro_espeak_synthesize(textPointer, voicePointer, dataPath,
                                                       wavPath, eventsPath,
                                                       buffer.baseAddress, buffer.count)
                            }
                        }
                    }
                }
            }
        }
        guard result == 0 else {
            let message = String(cString: errorBuffer)
            throw AlignmentError.invalidInput(message.isEmpty ? "eSpeak-NG synthesis failed" : message)
        }
    }

    private static func launchDoubleArgument(_ name: String, default defaultValue: Double) -> Double {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: name),
              arguments.indices.contains(index + 1),
              let value = Double(arguments[index + 1]) else { return defaultValue }
        return value
    }

    private static func parseMarks(at url: URL) throws -> (words: [WordMark], phonemes: [PhonemeMark]) {
        let content = try String(contentsOf: url, encoding: .utf8)
        var words = [WordMark]()
        var phonemes = [PhonemeMark]()
        for line in content.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 5,
                  let type = Int(fields[0]), let location = Int(fields[1]),
                  let length = Int(fields[2]), let milliseconds = Double(fields[3]) else { continue }
            let range = NSRange(location: max(0, location - 1), length: max(1, length))
            if type == 1 {
                words.append(WordMark(range: range, time: milliseconds / 1000))
            } else if type == 7 {
                phonemes.append(PhonemeMark(range: range, time: milliseconds / 1000, symbol: String(fields[4])))
            }
        }
        guard !words.isEmpty else { throw AlignmentError.invalidInput("No word marks found in TSV") }
        return (words, phonemes)
    }

    private static func peakResidentMiB() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return .nan }
        return Double(usage.ru_maxrss) / 1_048_576
    }
}
