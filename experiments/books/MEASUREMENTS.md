# Book measurements

Phase 0 measurements for [the book support plan](../../docs/books-plan.md). The chapter text and audio are local
ignored data, so this file records the snapshot rather than bundling the book.

## Generation of one chapter

2026-12-17, iPhone 14 Pro, app active, the current generation path (the whole chapter is generated before
playback).

| | Value |
|---|---|
| Text | 4,896 words, 26,568 UTF-16 code units |
| Audio | 27:03, AAC 64 kbit/s, mono, 24 kHz |
| File size | 13.2 MB, about 29 MB per hour of audio |
| Word timings | 5,614 tokens covering the whole text and duration; no overlaps; largest gap 0.57 s |
| Generation time | about 1 minute with Kokoro and about 1 minute with Phonon, timed by hand |
| Speed | about 27× faster than playback for both engines |

The run already includes the thermal throttling known from earlier engine work; a longer run is not expected to
change the conclusion.

## One huge chapter

2026-12-17, iPhone 14 Pro, app active. Episode 15 ("Circe") of Joyce's *Ulysses*, an exceptionally long chapter;
ordinary novel chapters are several times shorter.

| | Value |
|---|---|
| Text | 38,058 words, 230,630 UTF-16 code units (232 KB) |
| Audio | 4:14:02, AAC 64 kbit/s, 124 MB |
| Word timings | 47,431 tokens covering the whole text and duration; no overlaps; largest gap 0.57 s; 4.4 MB of JSON |
| Generation time | about 12:15 with Kokoro, timed by hand; the last minute is spent at 99 % |
| Speed | about 21× playback overall, about 23× for synthesis alone |
| Temporary space | about 1.46 GB, computed: synthesis writes 32-bit float PCM to `speech.caf` (about 350 MB per hour of audio) before the M4A exists |
| Reader | opens and scrolls without visible slowdown |

The minute at 99 % is `TTSService.convertToM4A`, which encodes the whole CAF to AAC after synthesis. Progress
stops at 0.99 until it finishes.

## Conclusions

- A 10-hour book takes about 300 MB of generated audio.
- Generating the next chapter while the current one plays leaves a large margin: no wait between chapters while
  the app is active.
- A chapter works as one audio file with one token array, even at four hours. Technical audio segments are not
  needed for correctness or for the reader.
- The costs of a huge chapter without segments: starting it waits for the whole chapter (12 minutes for "Circe"),
  and generation needs free space of about 12× the final audio size for the temporary CAF.
- Speed falls from about 27× on a short chapter to about 21× on a four-hour one, consistent with throttling.
- Starting a chapter that has no audio yet waits for the whole chapter, about 1 minute per 27 minutes of audio.
  Streaming the first sound earlier is a separate task, not part of book support.
- Peak memory does not grow with chapter length, because the text is generated in chunks.
- The reader handles this chapter in daily use.

- Word timings take about 1.1 MB of JSON per hour of audio in both chapters.

## Not measured

A book of 200–300 chapters is checked in Phase 3, after import can create one. The plan's storage rules address
the expected cost instead.
