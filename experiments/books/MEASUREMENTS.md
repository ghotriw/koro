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

## Conclusions

- A 10-hour book takes about 300 MB of generated audio.
- Generating the next chapter while the current one plays leaves a large margin: no wait between chapters while
  the app is active.
- A 27-minute chapter works as one audio file with one token array. Technical audio segments are not needed for
  ordinary chapters.
- Starting a chapter that has no audio yet waits for the whole chapter, about 1 minute per 27 minutes of audio.
  Streaming the first sound earlier is a separate task, not part of book support.
- Peak memory does not grow with chapter length, because the text is generated in chunks.
- The reader handles this chapter in daily use.

## Not measured yet

- A book of 200–300 chapters: book screen, chapter list, progress, sync manifest.
- One huge chapter, many times longer than this one: generation as one file and reader load time.
- Temporary disk space during generation.
