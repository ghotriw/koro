import ESpeakBridge
import Foundation
import SpeechAlignmentCore

public struct ESpeakReference {
    public let wavURL: URL
    public let wordMarks: [WordMark]
    public let phonemeMarks: [PhonemeMark]
}

public enum ESpeakReferenceSynthesizer {
    public static func synthesize(
        text: String, voice: String = "en-us", directory: URL,
        cancellation: AlignmentCancellationToken
    ) throws -> ESpeakReference {
        #if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
            guard !text.utf8.contains(0) else {
                throw AlignmentError.invalidInput("Speech text contains a NUL character")
            }
            try Task.checkCancellation()
            guard !cancellation.isCancelled else { throw CancellationError() }
            guard let frameworkBundle = Bundle(identifier: "com.kokoro.espeakng"),
                let dataBundle = frameworkBundle.url(forResource: "espeak-ng-data", withExtension: "bundle")
            else {
                throw AlignmentError.invalidInput("eSpeak-NG data bundle was not found in ESpeakNG.framework")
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
                                    // eSpeak-NG asks on this thread, so the current task answers too.
                                    koro_espeak_synthesize(
                                        textPointer, voicePointer, dataPath,
                                        wavPath, eventsPath,
                                        { context in
                                            let token = Unmanaged<AlignmentCancellationToken>
                                                .fromOpaque(context!).takeUnretainedValue()
                                            return token.isCancelled || Task.isCancelled ? 1 : 0
                                        }, Unmanaged.passUnretained(cancellation).toOpaque(),
                                        buffer.baseAddress, buffer.count)
                                }
                            }
                        }
                    }
                }
            }
            if result == KORO_ESPEAK_CANCELLED || cancellation.isCancelled || Task.isCancelled {
                throw CancellationError()
            }
            guard result == 0 else {
                let message = String(
                    decoding: errorBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                throw AlignmentError.invalidInput(message.isEmpty ? "eSpeak-NG synthesis failed" : message)
            }

            let content = try String(contentsOf: eventsURL, encoding: .utf8)
            let (words, phonemes) = try parseEvents(content, speechText: text, cancellation: cancellation)
            try? FileManager.default.removeItem(at: eventsURL)
            return ESpeakReference(wavURL: wavURL, wordMarks: words, phonemeMarks: phonemes)
        #else
            throw AlignmentError.invalidInput("eSpeak-NG synthesis is only available on iOS and native macOS")
        #endif
    }

    /// eSpeak positions are one-based Unicode scalar offsets in the exact synthesized text.
    public static func parseEvents(
        _ content: String, speechText: String,
        cancellation: AlignmentCancellationToken? = nil
    ) throws
        -> (words: [WordMark], phonemes: [PhonemeMark])
    {
        var offsets = [0]
        offsets.reserveCapacity(speechText.utf8.count + 1)
        var utf16Index = 0
        for scalar in speechText.unicodeScalars {
            utf16Index += scalar.value > 0xffff ? 2 : 1
            offsets.append(utf16Index)
        }
        var words = [WordMark]()
        var phonemes = [PhonemeMark]()
        for (lineIndex, line) in content.split(whereSeparator: \.isNewline).enumerated() {
            if lineIndex.isMultiple(of: 256) && (cancellation?.isCancelled == true || Task.isCancelled) {
                throw CancellationError()
            }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 5,
                let type = Int(fields[0]), let location = Int(fields[1]),
                let length = Int(fields[2]), let milliseconds = Double(fields[3])
            else { continue }
            guard location > 0, location < offsets.count else { continue }
            let start = location - 1
            // Phoneme events have zero length but still identify one scalar.
            let end = start + min(max(1, length), offsets.count - 1 - start)
            let range = NSRange(location: offsets[start], length: offsets[end] - offsets[start])
            if type == 1 {
                words.append(WordMark(range: range, time: milliseconds / 1000))
            } else if type == 7 {
                phonemes.append(
                    PhonemeMark(
                        range: range, time: milliseconds / 1000,
                        symbol: String(fields[4])))
            }
        }
        guard !words.isEmpty else { throw AlignmentError.invalidInput("eSpeak-NG produced no word events") }
        return (words, phonemes)
    }
}
