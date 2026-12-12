# Multipass benchmark

Reference comparison against the locally generated Echogarden `dtw` timelines.
All Swift runs used multipass with a coarse radius of ±360 s and a fine radius
of ±10 s. Source audio and reference JSON files are local ignored data, so the
table records the measured snapshot rather than bundling the books.

| Chapter | Audio length | Matched / reference words | P90 start | P90 end | P99 worst boundary | Max worst boundary | Overlaps / zero intervals |
|---|---:|---:|---:|---:|---:|---:|---:|
| The Letters from No One | 25:24 | 3,857 / 3,857 (100%) | 114 ms | 93 ms | 554 ms | 2.59 s | 0 / 0 |
| Talking About Colours | 5:45 | 758 / 760 (99.74%) | 509 ms | 507 ms | 2.41 s | 5.22 s | 0 / 0 |
| An Unexpected Party | 55:46 | 8,762 / 8,775 (99.85%) | 247 ms | 240 ms | 1.15 s | 3.49 s | 0 / 0 |

The small coverage gaps are tokenization differences between the transcript
and reference, not missing tokens from the Swift output. `benchmark.py` matches
words in sequence and prints unmatched counts for each run.

For `An Unexpected Party`, the full-backpointer ±10 s run took 33.18 s and
peaked at 287,096,832 bytes RSS (273.8 MiB) on macOS. Reducing the fine radius to ±8 s
lowered peak RSS to 249.2 MiB, but produced eight path steps touching the
artificial band edge; ±10 s produced none. The ±8 s run also had a few more
large errors around the two previously identified problem regions, so ±10 s
remains the default.

The ±6, ±10, and ±15 s A/B runs showed no measurable benefit from increasing
the radius beyond ±10 s. On the original resampler, ±10 and ±15 produced the
same word times. The midpoint coarse-path experiment also left word times
unchanged on the long chapter, while matching the intended path-collapse rule.

## Checkpointed DTW

Checkpointed and full backpointer modes produced identical word times on the
5:45 and 55:46 recordings. Checkpoints are saved every 60 seconds, with only
the active band stored. The final chapter run took 43.37 s and peaked at
82,083,840 bytes RSS (78.3 MiB), compared with 33.18 s and 273.8 MiB for full
backpointers. The extra runtime is the cost of recomputing each block during
backtrace.

## MFCC profile A/B

Both profiles used the same 60-second checkpoint blocks and ±10 s fine band.
The Echogarden profile was applied to both coarse and fine MFCC extraction.

| Chapter | Profile | P90 worst boundary | Max worst boundary |
|---|---|---:|---:|
| The Letters from No One | Legacy | 148 ms | 2.59 s |
|  | Echogarden | 207 ms | 7.52 s |
| Talking About Colours | Legacy | 546 ms | 5.46 s |
|  | Echogarden | 570 ms | 3.59 s |
| An Unexpected Party | Legacy | 329 ms | 3.49 s |
|  | Echogarden | 432 ms | 4.70 s |

The Echogarden profile did not improve the aggregate error distribution across
these recordings, so `legacy` remains the default. It improved the maximum
error on Talking About Colours but worsened its P90 slightly.

The streaming MFCC implementation produces identical word times to the
array-based MFCC implementation on the long chapter. Its feature frames are
stored in a flat Float32 buffer. The eSpeak C bridge now writes callback PCM
directly to WAV; the 54 MiB WAV and all 3,869 word events matched the previous
bridge output exactly.

These timings are reference agreement, not hand-labeled absolute accuracy.
`benchmark.py --audio ... --html ...` can mark start/end times and export
annotations. Random and worst-word samples are selected independently, so a
word may belong to both groups; manual metrics are reported separately by
sample type. The current editor still exposes algorithm outputs and has no
blind mode or waveform editor, so it is not ready for collecting a ground-truth
set.
