# Swift + eSpeak DTW experiment

Experimental macOS command-line prototype for word-level audio alignment.
eSpeak produces the reference audio and word events; Swift computes MFCC-like
features and performs windowed DTW.

## Run

Requirements: macOS, Xcode Command Line Tools, Homebrew `espeak`.

```sh
sh experiments/swift-espeak-dtw/run.sh input.mp3 transcript.txt tokens.json en-us
```

The voice defaults to `en-us`.
The output is a JSON array with `word`, UTF-16 `nsRange`, `startTime`, and
`endTime` fields.

Multipass with checkpointed path recovery is the default. A single-pass full
backpointer run remains available for comparison with `--mode single
--dtw-memory full`.

It first aligns coarse 80 ms features in a wide ±360 s band, then aligns the
10 ms features in a ±10 s band centered on the interpolated coarse path. Both
radii can be changed with `--coarse-radius-seconds` and
`--fine-radius-seconds`. `--dtw-memory full` selects the reference full-matrix
implementation; `--dtw-memory checkpointed` selects the bounded-memory method.
Use `--mode single --radius-seconds 45` to run a single pass.
The checkpoint block is 60 seconds for both passes. The coarse path uses the
midpoint when one reference frame maps to multiple source frames. The MFCC
profile defaults to `legacy`; use `--mfcc-profile echogarden` for a 40-filter
profile with 133.33–6855.5 Hz and 0.97 pre-emphasis. The output sidecar
(`tokens.sources.json`) records interpolated words and adjusted starts.

Compare a run to a reference timeline and build a listenable report:

```sh
python3 experiments/swift-espeak-dtw/benchmark.py \
  .tmp/tokens_without_ra.json .tmp/tokens_espeak_swift_phoneme_ends.json \
  --sources .tmp/tokens_espeak_swift_phoneme_ends.sources.json \
  --audio .tmp/test.mp3 --html .tmp/alignment-report.html \
  --csv .tmp/alignment-words.csv
```

When `--audio` is provided, the HTML report lets you mark actual word starts
and ends while listening, then download the hand-labeled rows as JSON. It
shows words with at least 250 ms disagreement for focused review.

The sidecar records word indices whose start times were interpolated. Runtime
and peak RSS can be supplied with `--runtime-seconds` and `--peak-memory-mib`
when measured around the alignment run.

## Current limits

- This is an experiment, not a production aligner.
- Multipass has been benchmarked on three English chapters; see
  [BENCHMARKS.md](BENCHMARKS.md). It is not validated across speakers or
  languages broadly.
- Audio decoding and MFCC extraction are streamed, and feature coefficients
  use one flat Float32 buffer. Checkpointed DTW used about 78 MiB peak RSS and
  took 43 seconds on the 55:46 chapter on macOS with the ±10 s fine band. This
  prototype has not yet been measured on iOS.
- Word starts use eSpeak word events. Missing event matches are interpolated.
- Word ends use eSpeak phoneme events when available and trim trailing source
  silence; fallback boundaries are used when phoneme events are absent.
- The input should be plain text. Markdown cleanup and directive processing
  from the Koro SAF script are not included.
- eSpeak is GPL licensed; distribution with an app needs a license review.

The implementation is based on experiments under `.tmp/`; generated audio,
JSON outputs, and local binaries stay out of Git.
