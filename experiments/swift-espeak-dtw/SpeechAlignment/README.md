# SpeechAlignment

Swift Package that contains the alignment engine and a separate macOS CLI.
It requires Swift tools 6.2 and builds in Swift 6 language mode.
`SpeechAlignmentCore` depends on Foundation and Apple's AVFoundation; it does
not launch processes or depend on eSpeak. The CLI owns the macOS `Process`
adapter and invokes the local eSpeak C bridge.

## Use the library

Add this package by local path and import `SpeechAlignmentCore`. Prepare a
Markdown document once, pass its `speechText` to the synthesizer, and pass the
same `AlignmentTranscript` to the engine. Returned `nsRange` values refer to
`displayText` (UTF-16), which should also be the text shown by the reader.

```swift
let transcript = try AlignmentTranscript.prepare(markdown: document)
// Synthesize transcript.speechText and collect WordMark / PhonemeMark values.
let result = try SpeechAlignment.align(
    sourceAudioURL: sourceAudioURL,
    referenceAudioURL: referenceAudioURL,
    transcript: transcript,
    wordMarks: wordMarks,
    phonemeMarks: phonemeMarks
)
```

The CLI can inspect the mapped transcript without audio:

```sh
swift run --package-path experiments/swift-espeak-dtw/SpeechAlignment \
  AlignmentCLI prepare-transcript document.md
```

It prints the TTS text, clean display text, and one UTF-16 `[location, length]`
pair per spoken word.

Preparation removes `{unspoken}…{endunspoken}` sections, then uses the same
Foundation Markdown mode as Koro's current inline cleanup. Speech normalization
matches Koro's smart-quote, punctuation-spacing, and compound-hyphen rules.
Ranges are derived from the clean display string, so normalization does not
shift the returned UTF-16 coordinates.

`AlignmentMode`, `AlignmentMemoryMode`, and `AlignmentMFCCProfile` are
configurable through `AlignmentOptions`. The library API accepts already
synthesized reference audio and eSpeak-compatible word/phoneme events so a
future iOS synthesizer can replace the CLI adapter.

## Build

```sh
swift build --package-path experiments/swift-espeak-dtw/SpeechAlignment -c release
swift build --package-path experiments/swift-espeak-dtw/SpeechAlignment \
  --target SpeechAlignmentCore --triple arm64-apple-ios-simulator -c release
```

The first command builds the macOS library and CLI. The second compiles only
the library for iOS Simulator. The package has not yet been integrated into the
Koro app or exercised on a physical iPhone. The eSpeak CLI bridge is GPL
licensed; the app still needs a synthesis backend and a distribution-license
decision before it can ship.
