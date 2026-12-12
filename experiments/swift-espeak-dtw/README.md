# Swift + eSpeak DTW experiment

Experimental macOS command-line prototype for word-level audio alignment.
eSpeak produces the reference audio and word events; Swift computes MFCC-like
features and performs windowed DTW.

## Run

Requirements: macOS, Xcode Command Line Tools, Homebrew `espeak`.

```sh
sh experiments/swift-espeak-dtw/run.sh input.mp3 transcript.txt tokens.json en-us --radius-seconds 45
```

The voice defaults to `en-us`; the search radius defaults to 45 seconds.
The output is a JSON array with `word`, UTF-16 `nsRange`, `startTime`, and
`endTime` fields.

## Current limits

- This is an experiment, not a production aligner.
- The DTW search uses a broad global band; multi-pass alignment is not enabled.
- Word starts use eSpeak word events. Missing event matches are interpolated.
- Word ends currently fall back to the next word start; phoneme callbacks are
  not enabled in the installed eSpeak build.
- The input should be plain text. Markdown cleanup and directive processing
  from the Koro SAF script are not included.
- eSpeak is GPL licensed; distribution with an app needs a license review.

The implementation is based on experiments under `.tmp/`; generated audio,
JSON outputs, and local binaries stay out of Git.
