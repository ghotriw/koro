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

The package embeds `mlalma/eSpeakNGSwift` 1.0.1 and calls its XCFramework's C
API from the benchmark bridge. The package is GPL-3.0; licensing review is
still needed before distribution.
