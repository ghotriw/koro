# eSpeak-NG full-cycle iPhone benchmark

Release build, iPhone 14 Pro. Each input was transcoded to AAC/M4A at 96 kbps
with `atempo=1`, matching the default audio conversion in
`.tmp/aling_for_koro.ts`. Full cycle includes Markdown and `{unspoken}` cleanup,
eSpeak-NG synthesis, event parsing, audio decode, MFCC, checkpointed multipass
DTW, token serialization, and report writing.

| Chapter | Audio | Words | Interpolated | eSpeak word / phoneme events | Synthesis | Alignment | Total | Process peak RSS |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Talking About Colours | 5:45 | 760 | 14 | 752 / 2,892 | 0.23 s | 3.05 s | 3.31 s | 128.3 MiB |
| The Letters from No One | 25:24 | 3,857 | 120 | 3,754 / 15,061 | 0.82 s | 16.25 s | 17.13 s | 177.6 MiB |
| An Unexpected Party | 55:46 | 8,775 | 302 | 8,497 / 32,730 | 1.69 s | 36.05 s | 37.85 s | 268.2 MiB |

All three outputs had 100% coverage against their corresponding token lists,
with no intersecting or zero-length intervals. The process RSS is `ru_maxrss`,
the process high-water mark; it is not a per-stage memory measurement.

## Timing comparison with saved baselines

The comparison tool reports the larger start/end boundary error per word.
These are comparisons with saved Echogarden or previous Swift/eSpeak outputs,
not hand-labeled ground truth.

| Chapter | Compared with | P50 | P90 | P95 | P99 | Maximum |
|---|---|---:|---:|---:|---:|---:|
| Talking About Colours | Echogarden | 56 ms | 526 ms | 928 ms | 1,960 ms | 5.22 s |
| The Letters from No One | Echogarden | 10 ms | 120 ms | 290 ms | 1,000 ms | 7.51 s |
| The Letters from No One | Previous Swift/eSpeak | 10 ms | 60 ms | 110 ms | 310 ms | 2.60 s |
| An Unexpected Party | Echogarden | 20 ms | 390 ms | 800 ms | 2,600 ms | 11.65 s |
| An Unexpected Party | Previous Swift/eSpeak | 10 ms | 130 ms | 300 ms | 1,400 ms | 11.25 s |

The Talking About Colours benchmark initially counted the two occurrences of
`bbclearningenglish.com` as two spoken tokens (`bbclearningenglish` and `com`).
The transcript tokenizer now keeps dotted domains as one token, matching the
displayed text; the final output matches all 760 Echogarden words.

## Fine-window A/B on An Unexpected Party

The same iPhone, Release build, M4A source, and eSpeak-NG reference were used;
only the fine DTW radius changed. The local interval is defined by Echogarden
word starts from 26:00 through 27:00 (85 words). Errors are the maximum of
each word's start and end boundary differences.

| Fine radius | Synthesis | Alignment | Total | Peak RSS | Global P90 / P99 / max vs Echogarden | 26:00–27:00 P50 / P90 / max | Local words >1 s |
|---:|---:|---:|---:|---:|---:|---:|---:|
| ±10 s | 1.69 s | 36.05 s | 37.85 s | 268.2 MiB | 390 ms / 2.60 s / 11.65 s | 4.47 s / 9.95 s / 11.65 s | 63 |
| ±15 s | 1.68 s | 43.36 s | 45.18 s | 275.4 MiB | 380 ms / 2.02 s / 4.70 s | 190 ms / 2.44 s / 4.13 s | 25 |
| ±20 s | 1.69 s | 49.99 s | 51.82 s | 273.1 MiB | 380 ms / 1.95 s / 4.70 s | 80 ms / 1.64 s / 4.31 s | 14 |
| ±30 s | 1.68 s | 64.29 s | 66.10 s | 275.7 MiB | 380 ms / 1.95 s / 4.70 s | 80 ms / 1.64 s / 4.31 s | 14 |

The ±20 s and ±30 s runs produced byte-identical token JSON. The wider window
did not improve the result further. At ±20 s, the word “deep” at Echogarden
1,589.76 s aligned to 1,590.78 s (end 1,591.28 s), compared with 1,601.41 s
in the ±10 s run. It is within 1.02 s of Echogarden and 0.23 s of the previous
Swift/eSpeak start.

The ±20 s radius was also checked on the other two chapters:

| Chapter | Total at ±10 s | Total at ±20 s | Peak RSS at ±20 s | Token JSON |
|---|---:|---:|---:|---|
| Talking About Colours | 3.31 s | 4.47 s | 131.5 MiB | Byte-identical |
| The Letters from No One | 17.13 s | 23.47 s | 180.1 MiB | Byte-identical |

The iPhone eSpeak-NG harness now defaults to ±20 s. The shared alignment core
and desktop CLI retain ±10 s by default; callers can continue to select either
radius explicitly.

The package embeds `mlalma/eSpeakNGSwift` 1.0.1 and calls its XCFramework's C
API from the benchmark bridge. The package is GPL-3.0; licensing review is
still needed before distribution.
