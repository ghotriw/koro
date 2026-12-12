import Foundation
import SpeechAlignmentCore

private func fail(_ message: String) -> Never {
    fputs("error: \(message)\n", stderr)
    exit(1)
}

private func synthesize(_ text: String, voice: String, bridgeURL: URL) throws -> (URL, [WordMark], [PhonemeMark]) {
    let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let transcriptURL=directory.appendingPathComponent("transcript.txt")
    let audioURL=directory.appendingPathComponent("reference.wav")
    let marksURL=directory.appendingPathComponent("marks.tsv")
    try text.write(to: transcriptURL, atomically: true, encoding: .utf8)

    let process=Process()
    process.executableURL=bridgeURL
    process.arguments=[transcriptURL.path,voice,audioURL.path,marksURL.path]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw NSError(domain: "eSpeak", code: Int(process.terminationStatus),
                      userInfo: [NSLocalizedDescriptionKey: "eSpeak bridge failed"])
    }

    let lines=try String(contentsOf: marksURL, encoding: .utf8).split(whereSeparator: \.isNewline)
    var words=[WordMark](), phonemes=[PhonemeMark]()
    for line in lines {
        let fields=line.split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count == 5, let type=Int(fields[0]), let location=Int(fields[1]),
              let length=Int(fields[2]), let milliseconds=Double(fields[3]) else { continue }
        let range=NSRange(location: max(0,location-1), length: max(1,length))
        let time=milliseconds/1000
        if type == 1 { words.append(WordMark(range: range, time: time)) }
        else if type == 7 { phonemes.append(PhonemeMark(range: range, time: time, symbol: String(fields[4]))) }
    }
    return (audioURL,words,phonemes)
}

private func option(_ name: String, in arguments: [String], default value: Double) -> Double {
    guard let index=arguments.firstIndex(of: name), index+1 < arguments.count,
          let parsed=Double(arguments[index+1]) else { return value }
    return parsed
}

private func run() throws {
    let arguments=CommandLine.arguments
    if arguments.count == 3 && arguments[1] == "prepare-transcript" {
        let input=try String(contentsOf: URL(fileURLWithPath: arguments[2]), encoding: .utf8)
        let prepared=try AlignmentTranscript.prepare(markdown: input)
        let json:[String:Any]=[
            "displayText":prepared.displayText,
            "speechText":prepared.speechText,
            "displayWordRanges":prepared.displayWordRanges.map { [$0.location,$0.length] }
        ]
        let data=try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted,.sortedKeys])
        print(String(decoding:data,as:UTF8.self))
        return
    }
    guard arguments.count >= 4 else {
        fail("Usage: AlignmentCLI AUDIO TRANSCRIPT.txt tokens.json [espeak-voice] [--mode multipass|single]")
    }
    let audioURL=URL(fileURLWithPath: arguments[1])
    let transcriptURL=URL(fileURLWithPath: arguments[2])
    let outputURL=URL(fileURLWithPath: arguments[3])
    let inputText=try String(contentsOf: transcriptURL, encoding: .utf8)
    let useMarkdown=arguments.contains("--markdown")
    let preparedTranscript=useMarkdown ? try AlignmentTranscript.prepare(markdown: inputText) : nil
    let speechText=preparedTranscript?.speechText ?? inputText
    let wordExpression=try NSRegularExpression(pattern: #"[\p{L}\p{N}]+(?:['’][\p{L}\p{N}]+)*"#)
    let wordCount=wordExpression.numberOfMatches(in: speechText, range: NSRange(speechText.startIndex...,in:speechText))
    let voice=arguments.count > 4 && !arguments[4].hasPrefix("--") ? arguments[4] : "en-us"
    let progress: AlignmentProgressHandler = { message in print(message); fflush(stdout) }
    print("[tts] synthesizing \(wordCount) words with eSpeak voice \(voice)")

    let bridgePath=ProcessInfo.processInfo.environment["ESPEAK_BRIDGE_PATH"]
        ?? URL(fileURLWithPath: arguments[0]).deletingLastPathComponent().appendingPathComponent(".espeak_bridge").path
    let (referenceURL,wordMarks,phonemeMarks)=try synthesize(speechText,voice:voice,bridgeURL:URL(fileURLWithPath:bridgePath))
    let modeValue=arguments.firstIndex(of: "--mode").flatMap { $0+1 < arguments.count ? arguments[$0+1] : nil } ?? "multipass"
    let memoryValue=arguments.firstIndex(of: "--dtw-memory").flatMap { $0+1 < arguments.count ? arguments[$0+1] : nil } ?? "checkpointed"
    let profileValue=arguments.firstIndex(of: "--mfcc-profile").flatMap { $0+1 < arguments.count ? arguments[$0+1] : nil } ?? "legacy"
    guard let mode=AlignmentMode(rawValue: modeValue) else { throw AlignmentError.invalidInput("Unknown mode '\(modeValue)'") }
    guard let memoryMode=AlignmentMemoryMode(rawValue: memoryValue) else { throw AlignmentError.invalidInput("Unknown DTW memory mode '\(memoryValue)'") }
    guard let profile=AlignmentMFCCProfile(rawValue: profileValue) else { throw AlignmentError.invalidInput("Unknown MFCC profile '\(profileValue)'") }
    let options=AlignmentOptions(mode: mode, memoryMode: memoryMode, mfccProfile: profile,
                                 coarseRadiusSeconds: option("--coarse-radius-seconds",in:arguments,default:360),
                                 fineRadiusSeconds: option("--fine-radius-seconds",in:arguments,default:AlignmentOptions.defaultFineRadiusSeconds),
                                 singleRadiusSeconds: option("--radius-seconds",in:arguments,default:45))
    let result: AlignmentResult
    if let preparedTranscript {
        result=try SpeechAlignment.align(sourceAudioURL: audioURL, referenceAudioURL: referenceURL,
                                         transcript: preparedTranscript, wordMarks: wordMarks,
                                         phonemeMarks: phonemeMarks, options: options, progress: progress)
    } else {
        result=try SpeechAlignment.align(sourceAudioURL: audioURL, referenceAudioURL: referenceURL,
                                         transcript: speechText, wordMarks: wordMarks,
                                         phonemeMarks: phonemeMarks, options: options, progress: progress)
    }
    try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let encoder=JSONEncoder(); encoder.outputFormatting=[.prettyPrinted,.sortedKeys]
    try encoder.encode(result.tokens).write(to: outputURL)
    let sidecar: [String:Any]=["interpolatedWordIndices":result.interpolatedWordIndices,
                               "adjustedStartWordIndices":result.adjustedStartWordIndices,
                               "phonemeEndWordCount":result.phonemeEndWordCount]
    let sidecarData=try JSONSerialization.data(withJSONObject: sidecar, options: [.prettyPrinted,.sortedKeys])
    try sidecarData.write(to: outputURL.deletingPathExtension().appendingPathExtension("sources.json"))
    print("[done] wrote \(result.tokens.count) words to \(outputURL.path)")
}

do { try run() } catch { fail(error.localizedDescription) }
