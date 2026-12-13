import Foundation
import SpeechAlignmentCore
import ESpeakBridge

public struct ESpeakReference {
    public let wavURL: URL
    public let wordMarks: [WordMark]
    public let phonemeMarks: [PhonemeMark]
}

public enum ESpeakReferenceSynthesizer {
    public static func synthesize(text: String, voice: String = "en-us", directory: URL,
                                  cancellation: AlignmentCancellationToken) throws -> ESpeakReference {
        #if os(iOS)
        try Task.checkCancellation()
        guard !cancellation.isCancelled else { throw CancellationError() }
        guard let frameworkBundle = Bundle(identifier: "com.kokoro.espeakng"),
              let dataBundle = frameworkBundle.url(forResource: "espeak-ng-data", withExtension: "bundle") else {
            throw AlignmentError.invalidInput("eSpeak-NG data bundle was not found in Koro")
        }

        let wavURL = directory.appendingPathComponent("reference.wav")
        let eventsURL = directory.appendingPathComponent("events.tsv")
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
        if cancellation.isCancelled || Task.isCancelled { throw CancellationError() }
        guard result == 0 else {
            let message = String(cString: errorBuffer)
            throw AlignmentError.invalidInput(message.isEmpty ? "eSpeak-NG synthesis failed" : message)
        }

        let content = try String(contentsOf: eventsURL, encoding: .utf8)
        var words = [WordMark]()
        var phonemes = [PhonemeMark]()
        for (lineIndex, line) in content.split(whereSeparator: \.isNewline).enumerated() {
            if lineIndex.isMultiple(of: 256) && (cancellation.isCancelled || Task.isCancelled) {
                throw CancellationError()
            }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 5,
                  let type = Int(fields[0]), let location = Int(fields[1]),
                  let length = Int(fields[2]), let milliseconds = Double(fields[3]) else { continue }
            let range = NSRange(location: max(0, location - 1), length: max(1, length))
            if type == 1 {
                words.append(WordMark(range: range, time: milliseconds / 1000))
            } else if type == 7 {
                phonemes.append(PhonemeMark(range: range, time: milliseconds / 1000,
                                            symbol: String(fields[4])))
            }
        }
        guard !words.isEmpty else { throw AlignmentError.invalidInput("eSpeak-NG produced no word events") }
        try? FileManager.default.removeItem(at: eventsURL)
        return ESpeakReference(wavURL: wavURL, wordMarks: words, phonemeMarks: phonemes)
        #else
        throw AlignmentError.invalidInput("eSpeak-NG synthesis is only available on iOS")
        #endif
    }

    public static func cancel() {
        #if os(iOS)
        koro_espeak_cancel()
        #endif
    }
}
