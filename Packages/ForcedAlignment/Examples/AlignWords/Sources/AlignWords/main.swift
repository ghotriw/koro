import ForcedAlignment
import ForcedAlignmentApple
import ForcedAlignmentESpeak
// Prints when each word of a text is said in a recording:
//   swift run -c release AlignWords chapter.m4a chapter.txt
import Foundation

guard CommandLine.arguments.count == 3 else {
    print("usage: AlignWords AUDIO TEXT")
    exit(2)
}
let audio = URL(fileURLWithPath: CommandLine.arguments[1])
let text = try String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8)

var aligner = ForcedAligner(reference: ESpeakSynthesizer())
if #available(macOS 26, *) { aligner.recognizer = AppleRecognizer() }

let result = try await aligner.align(audio: audio, text: text)
if !result.recognition.isUsed {
    // The times are still there, only less accurate.
    FileHandle.standardError.write(Data("Aligned by the sound alone: \(result.recognition)\n".utf8))
}
for word in result.words {
    print(String(format: "%.2f\t%.2f\t%@", word.start, word.end, word.text))
}
