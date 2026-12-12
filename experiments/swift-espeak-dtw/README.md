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

For long recordings, an experimental two-pass mode is available:

```sh
sh experiments/swift-espeak-dtw/run.sh input.mp3 transcript.txt tokens.json en-us --mode multipass
```

It first aligns coarse 80 ms features in a wide ±360 s band, then aligns the
10 ms features in a ±10 s band centered on the interpolated coarse path. Both
radii can be changed with `--coarse-radius-seconds` and
`--fine-radius-seconds`. The coarse path uses the midpoint when one reference
frame maps to multiple source frames. The output sidecar (`tokens.sources.json`)
records interpolated words and starts adjusted to remain strictly increasing.

Compare a run to a reference timeline and build a listenable report:

```sh
python3 experiments/swift-espeak-dtw/benchmark.py \
  .tmp/tokens_without_ra.json .tmp/tokens_espeak_swift_phoneme_ends.json \
  --sources .tmp/tokens_espeak_swift_phoneme_ends.sources.json \
  --audio .tmp/test.mp3 --html .tmp/alignment-report.html \
  --csv .tmp/alignment-words.csv
```

The sidecar records word indices whose start times were interpolated. Runtime
and peak RSS can be supplied with `--runtime-seconds` and `--peak-memory-mib`
when measured around the alignment run.

## Current limits

- This is an experiment, not a production aligner.
- Multipass has been benchmarked on three English chapters; see
  [BENCHMARKS.md](BENCHMARKS.md). It is not validated across speakers or
  languages broadly.
- Audio decoding and MFCC extraction are streamed, and feature coefficients
  use one flat Float32 buffer. The 55:46 chapter used about 274 MiB peak RSS
  and took about 33 seconds on macOS with the ±10 s fine band. This is much
  lower than the original implementation, but still above the 250 MiB target
  and not yet measured on iOS.
- Word starts use eSpeak word events. Missing event matches are interpolated.
- Word ends use eSpeak phoneme events when available and trim trailing source
  silence; fallback boundaries are used when phoneme events are absent.
- The input should be plain text. Markdown cleanup and directive processing
  from the Koro SAF script are not included.
- eSpeak is GPL licensed; distribution with an app needs a license review.

The implementation is based on experiments under `.tmp/`; generated audio,
JSON outputs, and local binaries stay out of Git.
