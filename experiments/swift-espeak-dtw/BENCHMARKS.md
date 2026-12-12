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

For `An Unexpected Party`, the final ±10 s run took 33.18 s and peaked at
287,096,832 bytes RSS (273.8 MiB) on macOS. Reducing the fine radius to ±8 s
lowered peak RSS to 249.2 MiB, but produced eight path steps touching the
artificial band edge; ±10 s produced none. The ±8 s run also had a few more
large errors around the two previously identified problem regions, so ±10 s
remains the default.

The ±6, ±10, and ±15 s A/B runs showed no measurable benefit from increasing
the radius beyond ±10 s. On the original resampler, ±10 and ±15 produced the
same word times. The midpoint coarse-path experiment also left word times
unchanged on the long chapter, while matching the intended path-collapse rule.

The streaming MFCC implementation produces identical word times to the
array-based MFCC implementation on the long chapter. Its feature frames are
stored in a flat Float32 buffer. The eSpeak C bridge now writes callback PCM
directly to WAV; the 54 MiB WAV and all 3,869 word events matched the previous
bridge output exactly.

These timings are reference agreement, not hand-labeled absolute accuracy.
