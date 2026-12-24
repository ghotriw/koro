import AVFoundation
import AppleTranscription
import AudioProcessing
import Foundation
import SpeechAlignmentRuntime

@testable import SpeechAlignmentCore

// Speaks a text with an Apple voice, which reports when each word starts, and aligns that recording with the
// eSpeak-NG voices given. The reported times are the truth the alignment is measured against.
//
//   AlignmentLanguages voices <language prefix>
//   AlignmentLanguages speak <Apple voice identifier> <text file> <output folder>
//   AlignmentLanguages align <output folder> <eSpeak voice>...
//   AlignmentLanguages words <text file>
//   AlignmentLanguages hear <locale> <output folder>: what SpeechTranscriber hears, to heard.json
//   AlignmentLanguages heard <output folder>: aligns with heard.json too, and writes the starts to hybrid.json
//   AlignmentLanguages book <locale or -> <output folder>: all the app does, with or without the transcriber
//   AlignmentLanguages dump <output folder>: what transcriber/ needs, the features and today's starts

struct TruthWord: Codable {
    var location: Int
    var length: Int
    var time: Double
    /// Set by stress.py: a pause was inserted before the word.
    var paused: Bool?
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

/// Speaks paragraph by paragraph: a long utterance comes back incomplete, and its markers count from its own start.
final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var file: AVAudioFile?
    private var frames = 0
    private var finished = false

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finished = true
    }

    func speak(_ text: String, voice: AVSpeechSynthesisVoice, to folder: URL) throws {
        synthesizer.delegate = self
        let url = folder.appendingPathComponent("source.wav")
        var words: [TruthWord] = []
        var paragraphs: [NSRange] = []
        let whole = text as NSString
        whole.enumerateSubstrings(in: NSRange(location: 0, length: whole.length), options: .byParagraphs) {
            _, range, _, _ in
            if range.length > 0 { paragraphs.append(range) }
        }
        for paragraph in paragraphs {
            let utterance = AVSpeechUtterance(string: whole.substring(with: paragraph))
            utterance.voice = voice
            let base = frames
            var markers: [AVSpeechSynthesisMarker] = []
            finished = false
            synthesizer.write(utterance) { [self] buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else { return }
                if file == nil {
                    file = try! AVAudioFile(
                        forWriting: url, settings: pcm.format.settings, commonFormat: pcm.format.commonFormat,
                        interleaved: pcm.format.isInterleaved)
                }
                try! file!.write(from: pcm)
                frames += Int(pcm.frameLength)
            } toMarkerCallback: {
                markers += $0
            }
            let limit = Date().addingTimeInterval(60)
            while !finished, Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            guard finished, let format = file?.processingFormat else { fail("\(voice.identifier) did not finish") }
            let bytes = Int(format.streamDescription.pointee.mBytesPerFrame)
            for marker in markers where marker.mark == .word {
                words.append(
                    TruthWord(
                        location: paragraph.location + marker.textRange.location, length: marker.textRange.length,
                        time: Double(base + Int(marker.byteSampleOffset) / bytes) / format.sampleRate))
            }
        }
        let rate = file!.processingFormat.sampleRate
        file = nil
        // Some voices report a word twice or out of order: keep the first report of each place, in text order, and
        // leave out what still goes back in time, since its truth is unknown.
        var seen = Set<Int>()
        let reported = words.count
        words = words.filter { seen.insert($0.location).inserted }.sorted { $0.location < $1.location }
        var kept: [TruthWord] = []
        for word in words where word.time >= (kept.last?.time ?? 0) { kept.append(word) }
        if kept.count != reported { print("dropped \(reported - kept.count) of \(reported) markers") }
        words = kept
        try JSONEncoder().encode(words).write(to: folder.appendingPathComponent("truth.json"))
        print(voice.identifier, "words", words.count, "last", words.last?.time ?? 0, "of", Double(frames) / rate)
    }
}

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    sorted.isEmpty ? .nan : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))]
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "voices":
    for voice in AVSpeechSynthesisVoice.speechVoices() where voice.language.hasPrefix(arguments[1]) {
        print(voice.language, voice.identifier, voice.quality.rawValue)
    }
case "speak":
    guard let voice = AVSpeechSynthesisVoice(identifier: arguments[1]) else { fail("no voice \(arguments[1])") }
    let folder = URL(fileURLWithPath: arguments[3])
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let text = try String(contentsOfFile: arguments[2], encoding: .utf8)
    try Data(text.utf8).write(to: folder.appendingPathComponent("text.txt"))
    try Speaker().speak(text, voice: voice, to: folder)
case "words":
    let text = try String(contentsOfFile: arguments[1], encoding: .utf8)
    let prepared = try AlignmentTranscript.prepare(renderedText: text)
    print(prepared.displayWordRanges.map { (text as NSString).substring(with: $0) }.joined(separator: "|"))
case "align":
    let folder = URL(fileURLWithPath: arguments[1])
    let text = try String(contentsOf: folder.appendingPathComponent("text.txt"), encoding: .utf8)
    let truth = try JSONDecoder().decode(
        [TruthWord].self, from: Data(contentsOf: folder.appendingPathComponent("truth.json")))
    for voice in arguments.dropFirst(2) {
        let label = "\(folder.lastPathComponent)\t\(voice)"
        do {
            let transcript = try AlignmentTranscript.prepare(renderedText: text)
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: scratch) }
            let reference = try ESpeakReferenceSynthesizer.synthesize(
                text: transcript.speechText, voice: voice, directory: scratch, cancellation: .init())
            let result = try SpeechAlignment.align(
                sourceAudioURL: folder.appendingPathComponent("source.wav"), referenceAudioURL: reference.wavURL,
                transcript: transcript, wordMarks: reference.wordMarks, phonemeMarks: reference.phonemeMarks,
                applyTranscriptAudioDirectives: false)
            // A true word counts as found when an aligned word starts at the same place in the text.
            let starts = Dictionary(result.tokens.map { ($0.nsRange[0], $0.startTime) }) { first, _ in first }
            let errors = truth.compactMap { word in starts[word.location].map { abs($0 - word.time) } }.sorted()
            let signed = truth.compactMap { word in starts[word.location].map { $0 - word.time } }.sorted()
            func share(over limit: Double) -> Double {
                100 * Double(errors.filter { $0 > limit }.count) / Double(max(1, errors.count))
            }
            if truth.contains(where: { $0.paused != nil }) {
                for paused in [true, false] {
                    let late = truth.filter { $0.paused == paused }.compactMap { word in
                        starts[word.location].map { $0 - word.time }
                    }
                    let far = late.filter { abs($0) > 0.5 }
                    print(
                        label, paused ? "after a pause" : "other words", "\(late.count)",
                        String(
                            format: "over 0.5 s: %.1f%%, of them early: %d of %d",
                            100 * Double(far.count) / Double(max(1, late.count)), far.filter { $0 < 0 }.count, far.count
                        ),
                        separator: "\t")
                }
            }
            if ProcessInfo.processInfo.environment["OUTLIERS"] != nil {
                for word in truth {
                    guard let start = starts[word.location], abs(start - word.time) > 0.4 else { continue }
                    let near = NSRange(
                        location: word.location, length: min(30, (text as NSString).length - word.location))
                    let shown = (text as NSString).substring(with: near).replacingOccurrences(of: "\n", with: "¶")
                    print(String(format: "   truth %.2f aligned %.2f", word.time, start), shown)
                }
            }
            print(
                label, "\(truth.count)", "\(result.tokens.count)", "\(errors.count)", "\(reference.wordMarks.count)",
                "\(result.interpolatedWordIndices.count)",
                String(
                    format: "%.0f\t%.0f\t%.0f\t%.0f\t%.1f\t%.1f\t%.0f", percentile(errors, 0.5) * 1000,
                    percentile(errors, 0.9) * 1000, percentile(errors, 0.95) * 1000, (errors.last ?? .nan) * 1000,
                    share(over: 0.2), share(over: 0.5), percentile(signed, 0.5) * 1000), separator: "\t")
        } catch {
            print(label, "FAILED: \(error.localizedDescription)", separator: "\t")
        }
    }
case "hear":
    let folder = URL(fileURLWithPath: arguments[2])
    let locale = Locale(identifier: arguments[1])
    try await AppleTranscriber.installModel(for: locale)
    let clock = Date()
    let heard = try await AppleTranscriber.transcribe(folder.appendingPathComponent("source.wav"), locale: locale)
    let list: [[Any]] = heard.map { [$0.text, $0.start, $0.end] }
    try JSONSerialization.data(withJSONObject: list).write(to: folder.appendingPathComponent("heard.json"))
    print(folder.lastPathComponent, "\(heard.count) words", String(format: "%.1f s", Date().timeIntervalSince(clock)))
case "heard":
    let folder = URL(fileURLWithPath: arguments[1])
    let text = try String(contentsOf: folder.appendingPathComponent("text.txt"), encoding: .utf8)
    let transcript = try AlignmentTranscript.prepare(renderedText: text)
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let reference = try ESpeakReferenceSynthesizer.synthesize(
        text: transcript.speechText, directory: scratch, cancellation: .init())
    let heard = try JSONSerialization.jsonObject(
        with: Data(contentsOf: folder.appendingPathComponent("heard.json")))
    let heardWords: [HeardWord] = (heard as? [[Any]] ?? []).compactMap { item in
        guard let text = item[0] as? String, let start = item[1] as? Double, let end = item[2] as? Double else {
            return nil
        }
        return HeardWord(text: text, start: start, end: end)
    }
    let clock = Date()
    let result = try SpeechAlignment.align(
        sourceAudioURL: folder.appendingPathComponent("source.wav"), referenceAudioURL: reference.wavURL,
        transcript: transcript, wordMarks: reference.wordMarks, phonemeMarks: reference.phonemeMarks,
        heardWords: heardWords, applyTranscriptAudioDirectives: false
    ) { progress in
        if case .diagnostic(let message) = progress, message.contains("heard") || message.contains("coarse pass") {
            print(folder.lastPathComponent, message)
        }
    }
    let starts = result.tokens.map { [Double($0.nsRange[0]), $0.startTime] }
    try JSONSerialization.data(withJSONObject: starts).write(to: folder.appendingPathComponent("hybrid.json"))
    print(folder.lastPathComponent, String(format: "%.1f s", Date().timeIntervalSince(clock)))
case "book":
    let folder = URL(fileURLWithPath: arguments[2])
    let text = try String(contentsOf: folder.appendingPathComponent("text.txt"), encoding: .utf8)
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let locale = Locale(identifier: arguments[1])
    let recognizer: SpeechRecognizer = { audio, progress in
        try await AppleTranscriber.transcribe(audio, locale: locale) { progress(.listening($0)) }
    }
    let clock = Date()
    let run = try await BookAlignment.run(
        source: folder.appendingPathComponent("source.wav"), transcript: .prepare(renderedText: text),
        directory: scratch, encoding: AlignmentEncoding(codec: .aac, kbps: 64, stereo: false),
        recognizer: arguments[1] == "-" ? nil : recognizer)
    let starts = run.result.tokens.map { [Double($0.nsRange[0]), $0.startTime] }
    try JSONSerialization.data(withJSONObject: starts).write(to: folder.appendingPathComponent("hybrid.json"))
    print(
        folder.lastPathComponent,
        String(
            format: "%.1f s: audio %.1f, reference %.1f, the rest %.1f", Date().timeIntervalSince(clock),
            run.preparationSeconds, run.synthesisSeconds, run.alignmentSeconds))
case "dump":
    let folder = URL(fileURLWithPath: arguments[1])
    let source = folder.appendingPathComponent("source.wav")
    let text = try String(contentsOf: folder.appendingPathComponent("text.txt"), encoding: .utf8)
    let transcript = try AlignmentTranscript.prepare(renderedText: text)
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let reference = try ESpeakReferenceSynthesizer.synthesize(
        text: transcript.speechText, directory: scratch, cancellation: .init())
    let result = try SpeechAlignment.align(
        sourceAudioURL: source, referenceAudioURL: reference.wavURL, transcript: transcript,
        wordMarks: reference.wordMarks, phonemeMarks: reference.phonemeMarks, applyTranscriptAudioDirectives: false)
    var lastRow = 0
    for (name, url) in [("ref", reference.wavURL), ("src", source)] {
        let features = try extractAudioFeatures(
            url, includeCoarse: false, includeRMS: false, profile: AlignmentMFCCProfile.legacy.rawValue
        ) { _ in }
        try features.fine.coefficients.withUnsafeBytes { Data($0) }
            .write(to: folder.appendingPathComponent("\(name).f32"))
        if name == "ref" { lastRow = features.fine.frameCount - 1 }
    }
    let spoken = words(transcript.speechText)
    let marks = reference.wordMarks
    // Words eSpeak-NG reported no event for have no row, and are left out.
    let list = spoken.indices.compactMap { index -> [String: Any]? in
        let range = spoken[index].range
        let inside = range.location..<NSMaxRange(range)
        guard let mark = marks.first(where: { inside.contains($0.range.location) }) else { return nil }
        let token = result.tokens[index]
        return [
            "location": token.nsRange[0], "text": spoken[index].text, "row": min(lastRow, Int(mark.time * 100)),
            "start": token.startTime,
        ]
    }
    try JSONSerialization.data(withJSONObject: list).write(to: folder.appendingPathComponent("koro.json"))
    print(folder.lastPathComponent, "\(list.count) of \(spoken.count) words")
default:
    fail("see the head of main.swift")
}
