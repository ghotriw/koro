import AVFoundation
import Foundation
import Speech

// Writes what SpeechTranscriber hears, on this Mac, as [[text, start, end]].
//
//   swiftc -O -parse-as-library transcribe.swift -o transcribe
//   transcribe <locale> <audio file> <heard.json>

@main
struct Transcribe {
    static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 4,
            let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: arguments[1]))
        else {
            print("usage: transcribe <supported locale> <audio file> <heard.json>")
            exit(1)
        }
        let transcriber = SpeechTranscriber(
            locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            print("downloading the model for", locale.identifier)
            try await request.downloadAndInstall()
        }
        let results = Task { () -> [[Any]] in
            var heard: [[Any]] = []
            for try await result in transcriber.results {
                for run in result.text.runs {
                    guard let time = run.audioTimeRange else { continue }
                    heard.append([String(result.text[run.range].characters), time.start.seconds, time.end.seconds])
                }
            }
            return heard
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let start = Date()
        if let last = try await analyzer.analyzeSequence(
            from: AVAudioFile(forReading: URL(fileURLWithPath: arguments[2])))
        {
            try await analyzer.finalizeAndFinish(through: last)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        let heard = try await results.value
        try JSONSerialization.data(withJSONObject: heard).write(to: URL(fileURLWithPath: arguments[3]))
        print(locale.identifier, "\(heard.count) words in \(Int(Date().timeIntervalSince(start))) s")
    }
}
