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

Preparation parses leading `{title}`, `{skip}`, and `{ignore}` directives.
`{unspoken}…{endunspoken}` and the static/vocabulary markers supported by the
original Koro alignment script remain in `displayText` but are omitted from
`speechText`. The transcript carries an explicit UTF-16 map from speech words
to displayed words, including one-to-many mappings such as a hyphenated display
word normalized into two spoken words; alignment merges those timings back into
one displayed token. Speech normalization matches Koro's smart-quote,
punctuation-spacing, and compound-hyphen rules.

Pass the prepared transcript directly to `SpeechAlignment.align` to apply its
`{skip}` and `{ignore}` directives. `{skip}` trims the source-analysis
timeline; `{ignore}` masks its listed ranges during feature extraction.

`AlignmentAudioPreparation.prepare` creates the final trimmed and tempo-adjusted
M4A. When given `alignmentAudioURL`, it also creates a second M4A with ignore
ranges muted for alignment only; the final book audio remains unchanged in those
ranges. The CLI exposes this flow with `--markdown`, `--atempo`, and
`--audio-output`.

`AlignmentMode`, `AlignmentMemoryMode`, and `AlignmentMFCCProfile` are
configurable through `AlignmentOptions`. The alignment core accepts already
synthesized reference audio and eSpeak-compatible word/phoneme events; TTS stays
outside the core so platform-specific synthesizers can provide those inputs.

## Build

```sh
swift build --package-path experiments/swift-espeak-dtw/SpeechAlignment -c release
swift build --package-path experiments/swift-espeak-dtw/SpeechAlignment \
  --target SpeechAlignmentCore --triple arm64-apple-ios-simulator -c release
```

The first command builds the macOS library and CLI. The second compiles only
the library for iOS Simulator. The package has not yet been integrated into the
Koro app's production import flow. The eSpeak CLI bridge is GPL licensed; the
app still needs a distribution-license decision before it can ship.
