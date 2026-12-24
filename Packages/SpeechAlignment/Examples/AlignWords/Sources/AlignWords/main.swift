// Prints when each word of a text is said in a recording:
//   swift run -c release AlignWords chapter.m4a chapter.txt
import Foundation
import SpeechAlignment
import SpeechAlignmentApple
import SpeechAlignmentESpeak

guard CommandLine.arguments.count == 3 else {
    print("usage: AlignWords AUDIO TEXT")
    exit(2)
}
let audio = URL(fileURLWithPath: CommandLine.arguments[1])
let text = try String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8)

var aligner = SpeechAligner(reference: ESpeakSynthesizer())
if #available(macOS 26, *) { aligner.recognizer = AppleRecognizer() }

for word in try await aligner.align(audio: audio, text: text) {
    print(String(format: "%.2f\t%.2f\t%@", word.start, word.end, word.text))
}
