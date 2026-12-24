# KoroAlignment

Koro's side of alignment. The algorithm is in [swift-forced-alignment](https://github.com/ghotriw/swift-forced-alignment) and knows nothing of Koro.

- AudioProcessing encodes AAC and Opus, for speech Koro generates and for imported audio.
- KoroAlignment reads Koro's Markdown and its header directives (`AlignmentTranscript`), makes the final audio (trim,
  tempo, encoding) and aligns it (`BookAlignment.run`).

`BookAlignment.run` needs a fresh directory, and the caller removes it after saving the final audio. A compatible M4A
is copied as it is when it needs no trim and no tempo change. Ignore ranges stay audible: they are left out of the
analysis only. The reader must show the same text the word ranges were made for (`AlignmentTranscript.displayText`).

It uses `ESpeakSynthesizer`, so an app that ships it is distributed under GPL-3.0. AudioProcessing alone is not
affected.

Run `swift test --package-path Packages/KoroAlignment` from the repository root.
