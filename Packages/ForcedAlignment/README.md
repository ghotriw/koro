# ForcedAlignment

Finds when each word of a text is said in a recording of it, on the device. For iOS 18.2 and macOS 15 or later on
Apple silicon. English is the language it was measured with.

```swift
import ForcedAlignment
import ForcedAlignmentApple
import ForcedAlignmentESpeak

var aligner = ForcedAligner(reference: ESpeakSynthesizer())
if #available(iOS 26, macOS 26, *) { aligner.recognizer = AppleRecognizer() }

let result = try await aligner.align(audio: audioURL, text: text)
for word in result.words {
    print(word.text, word.start, word.end)
}
```

`AlignedWord` has the word, its UTF-16 range in the text, and its start and end in seconds. To highlight it in a
string use `Range(word.range, in: text)`. [AlignWords](Examples/AlignWords) is the same as a command-line tool.

## How it works

A synthetic voice reads the text. Its word times are known, so matching its sound to the recording (MFCC and dynamic
time warping) gives the times of the words there. A recognizer, when there is one, first hears the recording: the words
it shares with the text show where to look. Without one, or when it fails, the sound alone decides.
[The measurements](../../experiments/alignment-languages/README.md) say what it gains.

## Products and licenses

| Product | What it has | License of an app that ships it |
| --- | --- | --- |
| `ForcedAlignment` | The algorithm and the protocols for a voice and a recognizer | Yours; the code is [Apache-2.0](../../LICENSE) |
| `ForcedAlignmentApple` | `AppleRecognizer`, with `SpeechTranscriber` of iOS 26 and macOS 26 | Yours, the same |
| `ForcedAlignmentESpeak` | `ESpeakSynthesizer`, with [eSpeak-NG](https://github.com/espeak-ng/espeak-ng) | **GPL-3.0** for the app as a whole |

The third is the only voice included. For an app that cannot be GPL-3.0, write a `ReferenceSynthesizer` for another
voice. Swift Package Manager downloads eSpeak-NG for every client of the package, but links it only to those that use
the third product. See [the third-party notices](../../THIRD_PARTY_NOTICES.md) before distribution.

## More control

```swift
// Show progress. It is called from any thread.
let result = try await aligner.align(audio: audioURL, text: text) { step in
    switch step {
    case .recognizing(.listening(let share)): print("Listening", share)
    case .refining(let share): print("Aligning", share)
    default: break
    }
}

// Parts of the recording that are not in the text, in seconds.
try await aligner.align(audio: audioURL, text: text, ignoring: [0..<12.5])

// Everything after the first minute.
try await aligner.align(audio: audioURL, text: text, ignoring: [60..<.infinity])

// Parts of the text the recording does not say, such as captions.
let page = try AlignmentText(text, spokenRanges: ranges)
try await aligner.align(audio: audioURL, text: page)
```

- Cancel the task to stop.
- `AppleRecognizer` downloads a speech model when the device has none for the language.
  `AppleRecognizer(downloadsModel: false)` never does; `readiness()` and `installModel()` let the app do it ahead.
- A text the voice cannot read throws `AlignmentError.unreadText` or `.spelledOutText`.
- `isEstimated` marks a word the voice did not report; its start is a guess between its neighbours.

### Without the recognizer

A recognizer that fails does not fail the alignment: the words still get their times, only less accurate ones.
`result.recognition` says what happened.

| Outcome | Meaning |
| --- | --- |
| `.used(matched:)` | It helped. It heard this part of the text, from 0 to 1 |
| `.notRequested` | The aligner has no recognizer |
| `.notMatched(share:)` | It heard another text, another language or silence |
| `.stalled` | It showed no progress for two minutes |
| `.failed(error)` | It threw an error, for example because its model is missing |

`result.recognition.isUsed` is enough to decide whether to try again later.

### Your own voice or recognizer

Each is one function:

```swift
struct MyVoice: ReferenceSynthesizer {
    func synthesize(_ text: String, in directory: URL) async throws -> ReferenceSpeech {
        // Speak the text into a file and say when each word begins.
        ReferenceSpeech(audio: file, words: [WordMark(range: NSRange(location: 0, length: 5), time: 0.12)])
    }
}

struct MyRecognizer: SpeechRecognizer {
    func recognize(
        _ audio: URL, progress: @escaping @Sendable (RecognitionProgress) -> Void
    ) async throws -> [HeardWord] {
        [HeardWord(text: "Hello", start: 0.1, end: 0.5)]
    }
}
```

Wrong values from either do not stop the app. Marks that go back, lie outside the text or the audio, or are not numbers
throw `AlignmentError.invalidReference`, which says what is wrong. Heard words with impossible times are left out.

## Development

Run `swift test --package-path Packages/ForcedAlignment` from the repository root.
[The development guide](../../docs/development.md#espeak-ng) says how the eSpeak-NG framework is built and changed. It
has no slice for Mac Catalyst or the Intel Mac.
