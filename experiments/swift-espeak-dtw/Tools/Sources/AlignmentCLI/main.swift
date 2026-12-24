import Foundation
import KoroAlignment

@testable import ForcedAlignment
@testable import ForcedAlignmentESpeak

private func fail(_ message: String) -> Never {
    fputs("error: \(message)\n", stderr)
    exit(1)
}

private func synthesize(_ text: String, voice: String, bridgeURL: URL) throws -> (URL, [WordMark], [PhonemeMark]) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let transcriptURL = directory.appendingPathComponent("transcript.txt")
    let audioURL = directory.appendingPathComponent("reference.wav")
    let marksURL = directory.appendingPathComponent("marks.tsv")
    try text.write(to: transcriptURL, atomically: true, encoding: .utf8)

    let process = Process()
    process.executableURL = bridgeURL
    process.arguments = [transcriptURL.path, voice, audioURL.path, marksURL.path]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw NSError(
            domain: "eSpeak", code: Int(process.terminationStatus),
            userInfo: [NSLocalizedDescriptionKey: "eSpeak bridge failed"])
    }

    let (words, phonemes) = try ESpeakSynthesizer.parseEvents(
        String(contentsOf: marksURL, encoding: .utf8), speechText: text)
    return (audioURL, words, phonemes)
}

private struct Token: Encodable {
    let word: String
    let nsRange: [Int]
    let startTime: Double
    let endTime: Double
}

private func option(_ name: String, in arguments: [String], default value: Double) -> Double {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count,
        let parsed = Double(arguments[index + 1])
    else { return value }
    return parsed
}

private func run() async throws {
    let arguments = CommandLine.arguments
    if arguments.count == 3 && arguments[1] == "prepare-transcript" {
        let input = try AlignmentTranscript.decode(Data(contentsOf: URL(fileURLWithPath: arguments[2])))
        let prepared = try AlignmentTranscript.prepare(markdown: input)
        let json: [String: Any] = [
            "title": prepared.title as Any? ?? NSNull(),
            "skipSeconds": prepared.skipSeconds,
            "ignoreRanges": prepared.ignoreRanges.map { [$0.start, $0.end] },
            "displayText": prepared.displayText,
            "speechText": prepared.text.spokenText,
            "displayWordRanges": prepared.displayWordRanges.map { [$0.location, $0.length] },
            "speechWordToDisplayWord": prepared.text.wordOfSpokenWord,
        ]
        let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
        return
    }
    guard arguments.count >= 4 else {
        fail(
            "Usage: AlignmentCLI AUDIO TRANSCRIPT.txt tokens.json [espeak-voice] [--markdown] [--atempo VALUE] [--audio-output FILE]"
        )
    }
    let audioURL = URL(fileURLWithPath: arguments[1])
    let transcriptURL = URL(fileURLWithPath: arguments[2])
    let outputURL = URL(fileURLWithPath: arguments[3])
    let inputText = try AlignmentTranscript.decode(Data(contentsOf: transcriptURL))
    let useMarkdown = arguments.contains("--markdown")
    let preparedTranscript = useMarkdown ? try AlignmentTranscript.prepare(markdown: inputText) : nil
    let alignmentText = try preparedTranscript?.text ?? AlignmentText(inputText)
    let speechText = alignmentText.spokenText
    let wordExpression = try NSRegularExpression(pattern: #"[\p{L}\p{N}]+(?:['’][\p{L}\p{N}]+)*"#)
    let wordCount = wordExpression.numberOfMatches(
        in: speechText, range: NSRange(speechText.startIndex..., in: speechText))
    let voice = arguments.count > 4 && !arguments[4].hasPrefix("--") ? arguments[4] : "en-us"
    let progress: AlignmentEventHandler = { message in
        if case .diagnostic(let text) = message {
            print(text)
            fflush(stdout)
        }
    }
    print("[tts] synthesizing \(wordCount) words with eSpeak voice \(voice)")

    let bridgePath =
        ProcessInfo.processInfo.environment["ESPEAK_BRIDGE_PATH"]
        ?? URL(fileURLWithPath: arguments[0]).deletingLastPathComponent().appendingPathComponent(".espeak_bridge").path
    let (referenceURL, wordMarks, phonemeMarks) = try synthesize(
        speechText, voice: voice, bridgeURL: URL(fileURLWithPath: bridgePath))
    let tempo = option("--atempo", in: arguments, default: 1)
    guard tempo.isFinite, (0.5...2).contains(tempo) else {
        throw AlignmentError.invalidInput("--atempo must be between 0.5 and 2.0")
    }
    let audioOutput = arguments.firstIndex(of: "--audio-output").flatMap {
        $0 + 1 < arguments.count ? URL(fileURLWithPath: arguments[$0 + 1]) : nil
    }
    let skipSeconds = preparedTranscript?.skipSeconds ?? 0
    let ignoreRanges = preparedTranscript?.ignoreRanges ?? []
    let shouldPrepareAudio = skipSeconds > 0 || !ignoreRanges.isEmpty || tempo != 1 || audioOutput != nil
    let preparationDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "AlignmentAudio-\(UUID().uuidString)", isDirectory: true)
    var sourceForAlignment = audioURL
    var effectiveIgnoreRanges = ignoreRanges
    if shouldPrepareAudio {
        try FileManager.default.createDirectory(at: preparationDirectory, withIntermediateDirectories: true)
        let finalAudioURL = audioOutput ?? preparationDirectory.appendingPathComponent("prepared.m4a")
        let mutedAudioURL = preparationDirectory.appendingPathComponent("alignment-muted.m4a")
        try await AlignmentAudioPreparation.prepare(
            sourceURL: audioURL, finalAudioURL: finalAudioURL,
            alignmentAudioURL: ignoreRanges.isEmpty ? nil : mutedAudioURL,
            skipSeconds: skipSeconds, tempo: tempo,
            ignoreRanges: ignoreRanges)
        sourceForAlignment = ignoreRanges.isEmpty ? finalAudioURL : mutedAudioURL
        effectiveIgnoreRanges = []
        print("[audio] prepared \(finalAudioURL.path)")
    }
    defer { try? FileManager.default.removeItem(at: preparationDirectory) }
    let modeValue =
        arguments.firstIndex(of: "--mode").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil } ?? "multipass"
    let memoryValue =
        arguments.firstIndex(of: "--dtw-memory").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        ?? "checkpointed"
    let profileValue =
        arguments.firstIndex(of: "--mfcc-profile").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        ?? "legacy"
    guard let mode = AlignmentMode(rawValue: modeValue) else {
        throw AlignmentError.invalidInput("Unknown mode '\(modeValue)'")
    }
    guard let memoryMode = AlignmentMemoryMode(rawValue: memoryValue) else {
        throw AlignmentError.invalidInput("Unknown DTW memory mode '\(memoryValue)'")
    }
    guard let profile = AlignmentMFCCProfile(rawValue: profileValue) else {
        throw AlignmentError.invalidInput("Unknown MFCC profile '\(profileValue)'")
    }
    let options = AlignmentOptions(
        mode: mode, memoryMode: memoryMode, mfccProfile: profile,
        coarseRadiusSeconds: option("--coarse-radius-seconds", in: arguments, default: 360),
        fineRadiusSeconds: option(
            "--fine-radius-seconds", in: arguments, default: AlignmentOptions().fineRadiusSeconds),
        singleRadiusSeconds: option("--radius-seconds", in: arguments, default: 45),
        ignoreRanges: effectiveIgnoreRanges.map { $0.start..<$0.end })
    let result = try PreparedAlignment(
        sourceAudioURL: sourceForAlignment, referenceAudioURL: referenceURL,
        text: alignmentText, wordMarks: wordMarks, phonemeMarks: phonemeMarks,
        options: options, progress: progress
    ).align(progress: progress)
    try FileManager.default.createDirectory(
        at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(
        result.tokens.map {
            Token(
                word: $0.word, nsRange: [$0.range.location, $0.range.length], startTime: $0.startTime,
                endTime: $0.endTime)
        }
    ).write(to: outputURL)
    let sidecar: [String: Any] = [
        "interpolatedWordIndices": result.interpolatedWordIndices,
        "adjustedStartWordIndices": result.adjustedStartWordIndices,
        "phonemeEndWordCount": result.phonemeEndWordCount,
    ]
    let sidecarData = try JSONSerialization.data(withJSONObject: sidecar, options: [.prettyPrinted, .sortedKeys])
    try sidecarData.write(to: outputURL.deletingPathExtension().appendingPathExtension("sources.json"))
    print("[done] wrote \(result.tokens.count) words to \(outputURL.path)")
}

do { try await run() } catch { fail(error.localizedDescription) }
