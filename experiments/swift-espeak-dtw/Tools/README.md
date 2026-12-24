# ForcedAlignment

Experimental macOS CLI using the local packages in `../swift-forced-alignment` and
`Packages/KoroAlignment`. It requires macOS 15 or later and Swift tools 6.2 and builds in
Swift 6 language mode. It reaches into the algorithm's settings with `@testable`, so a
release build needs `-Xswiftc -enable-testing`. The CLI owns the macOS `Process` adapter
and invokes the local eSpeak C bridge.

To use the library in an app, see [its README](https://github.com/ghotriw/swift-forced-alignment).

The CLI can inspect the mapped transcript without audio:

```sh
swift run --package-path experiments/swift-espeak-dtw/Tools \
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

Pass the prepared transcript to `BookAlignment.run` to apply its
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
swift build --package-path experiments/swift-espeak-dtw/Tools -c release -Xswiftc -enable-testing
swift test --package-path ../swift-forced-alignment
```
