# SpeechAlignment

ESpeakNG.xcframework is linked on iOS and native macOS, on Apple silicon only. The macOS binary
requires macOS 15 or later, and Mac Catalyst has no matching slice.
[The development guide](../../docs/development.md#espeak-ng) says how it is built and changed. See
[third-party notices](../../THIRD_PARTY_NOTICES.md) before distribution.

SpeechAlignmentRuntime links eSpeak-NG, so an app that ships it is distributed under GPL-3.0.
AudioProcessing, SpeechAlignmentCore and AppleTranscription do not depend on eSpeak-NG and can be used under
[Apache-2.0](../../LICENSE) alone.

- AudioProcessing owns AAC conversion for Kokoro TTS and imported audio.
- SpeechAlignmentCore maps transcripts to UTF-16 ranges and aligns audio using MFCC and DTW. Words a
  recognizer heard, with rough times, tell it where to look; without them the sound alone decides.
- AppleTranscription hears those words on the device with SpeechTranscriber (iOS 26, macOS 26).
- SpeechAlignmentRuntime owns final audio preparation, the serialized C synthesis bridge
  and BookAlignment.run. Koro and the [iOS benchmark](../../experiments/swift-espeak-dtw/Tools/iOSBenchmark)
  call this same entry point on a background task.

`BookAlignment.run` takes the recognizer as a function and works without one, or when it fails.
[The measurements](../../experiments/alignment-languages/README.md) say what it gains.

Give each run a fresh directory. The caller owns cleanup after saving the final audio.
The runtime reuses compatible M4A when no trim or tempo change is needed. It aligns the
final audio and applies ignore ranges only to decoded analysis samples. The reader must
render the same display text used to compute token ranges.

Run `swift test --package-path Packages/SpeechAlignment` from the repository root.
The macOS CLI is a separate [experimental client](../../experiments/swift-espeak-dtw/Tools).
