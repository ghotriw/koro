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

## Storage of chapter documents

2026-12-18, MacBook with Apple M2 Pro, 16 GB, macOS 27.2.1 (26B131), Swift 6.4.4, release build. Not measured on
an iPhone. The tool is `experiments/books/StorageBench` (`./run.py <absolute EPUB paths>`); the books stay outside the
repository.

Setup: three temporary `@Model` types with `id`, `title`, `sortOrder`, `renderedTextLength`, `documentHash` and the
document. A: `Data`. B: `Data` with `@Attribute(.externalStorage)`. C: one JSON file per chapter next to the store;
the model keeps the relative path and the hash. Every scenario is a separate process, run 5 times; the table shows
medians. The store is on the internal SSD, the OS file cache is warm (purging it needs root), and the first run is
included. Footprint growth is `phys_footprint` at the end minus `phys_footprint` before the store opens, so opening
the container counts. The peak is `ledger_phys_footprint_peak` minus the same start and is not tabulated; the import runs before
the measured part of `write`. "list" fetches every entry sorted by `sortOrder` and
reads `id`, `title` and `renderedTextLength`, as a list does. "hashes" fetches every entry and reads `documentHash`,
as the sync manifest would. "open" fetches one entry by `sortOrder`, loads its document, checks the SHA-256 against
`documentHash`, decodes it with `DocumentCodec` and builds `TextProjection`.

### Document sizes

Canonical JSON (`DocumentCodec`), one document per chapter, and the same bytes compressed with LZFSE (for reference
only; the plan keeps JSON uncompressed).

| Book | Chapters | JSON median | JSON max | JSON sum | LZFSE median | LZFSE max | LZFSE sum |
|---|---:|---:|---:|---:|---:|---:|---:|
| *Complete Works of O. Henry* | 382 | 14.2 KiB | 49.8 KiB | 5.69 MiB | 5.6 KiB | 18.3 KiB | 2.21 MiB |
| *The Silo Saga Omnibus* | 300 | 10.1 KiB | 47.4 KiB | 3.07 MiB | 4.0 KiB | 16.6 KiB | 1.16 MiB |

LZFSE gives about 2.6× on both books. No chapter of these books exceeds 50 KiB.

### Results

Time in ms, footprint growth in MB. "Open" is the median chapter by document size, then the largest; its time splits
into opening the store, loading the bytes, hash check, decoding and projection.

*Complete Works of O. Henry* (382 chapters, 5.7 MB of JSON)

| Scenario | A time | A MB | B time | B MB | C time | C MB |
|---|---:|---:|---:|---:|---:|---:|
| write (open, insert, save) | 56.5 | 2.2 | 61.9 | 8.5 | 119.3 | 1.9 |
| list | 17.5 | 24.0 | 19.4 | 33.0 | 12.6 | 3.2 |
| list with `propertiesToFetch` | 17.3 | 24.0 | 18.9 | 31.2 | n/a | n/a |
| hashes | 17.1 | 24.1 | 18.4 | 31.2 | 11.7 | 3.4 |
| open, median chapter | 8.5 | 2.5 | 8.8 | 2.8 | 7.7 | 2.5 |
| open, largest chapter (49.8 KiB) | 8.7 | 2.9 | 9.2 | 3.2 | 8.5 | 2.9 |
| at rest | 6.4 MB | | 6.4 MB | | 6.1 MB | |

*The Silo Saga Omnibus* (300 chapters, 3.1 MB of JSON)

| Scenario | A time | A MB | B time | B MB | C time | C MB |
|---|---:|---:|---:|---:|---:|---:|
| write (open, insert, save) | 34.2 | 2.2 | 35.0 | 5.6 | 92.5 | 2.0 |
| list | 14.5 | 14.6 | 15.1 | 18.6 | 11.1 | 3.1 |
| list with `propertiesToFetch` | 13.8 | 14.6 | 14.7 | 18.5 | n/a | n/a |
| hashes | 13.6 | 14.7 | 13.8 | 18.7 | 10.3 | 3.2 |
| open, median chapter | 7.7 | 2.5 | 8.0 | 2.8 | 7.7 | 2.5 |
| open, largest chapter (47.4 KiB) | 9.1 | 2.8 | 8.8 | 3.1 | 8.3 | 2.8 |
| at rest | 3.5 MB | | 3.6 MB | | 3.4 MB | |

Opening one chapter takes about 8 ms in every variant, of which about 6.5 ms is opening the store; loading the bytes
takes 0.6 to 1.1 ms and decoding 0.3 ms (0.8 ms for the largest chapter).

### What B did on these books

B wrote no external file for either book: every document was stored inside `store.sqlite`, so the store is as large
as A's and `list` still reads the documents. `.externalStorage` moves a value out only above a size threshold. A
probe with 20 synthetic documents per size found it between 128 KiB (stored inline) and 256 KiB (external files),
so the real chapters, all below 50 KiB, never reach it.

To see B when it does apply, a synthetic book: 300 documents of 256 KiB of random bytes (79 MB, a stand-in for a book
of very long chapters; `open` is not run on it, because the bytes are not a document).

| Scenario | A time | A MB | B time | B MB | C time | C MB |
|---|---:|---:|---:|---:|---:|---:|
| list | 161.6 | 167.9 | 14.8 | 4.1 | 12.0 | 3.1 |
| list with `propertiesToFetch` | 160.9 | 168.2 | 14.8 | 4.1 | n/a | n/a |
| hashes | 160.2 | 168.5 | 13.9 | 4.3 | 11.5 | 3.2 |
| at rest | 79.2 MB (sqlite 79.0) | | 78.8 MB (300 external files) | | 78.8 MB (300 files) | |

### Observations

- A: a list or a hash pass loads every document, whatever the list reads. The footprint grows by about 4 times the
  JSON size (24 MB for 5.7 MB of JSON; 168 MB for 79 MB), and `propertiesToFetch` does not help.
- B: on books with ordinary chapters it is A, with a larger footprint in this run. It avoids the cost only for
  documents above the threshold, and the threshold is an undocumented implementation detail, so a book of ordinary
  chapters and one of very long chapters would behave differently.
- C: lists and hash passes stay at about 3 MB and 10 to 12 ms however large the documents are. Opening a chapter is
  no slower than in A or B (7.7 to 8.5 ms against 8.5 to 9.2 ms). Writing a book is slower (92 to 119 ms against
  34 to 62 ms for 300 to 382 files), which an import that already takes about 0.4 s does not notice.
- A mismatch between the store and the files, a half-written book, sync and backup of the files were not measured;
  they are the cost of C.

### Proposal (for discussion, not decided)

By the rule from the plan: A is out, because the chapter list pulls the documents (24 MB and 17.5 ms for O. Henry
against 3 MB and 12.6 ms for C, and 168 MB against 3 MB when chapters are large). Between B and C, B would win only
if its list did not read the documents and opening were not much slower. On the real books B's list reads them,
because no chapter reaches the external-storage threshold, so the rule picks **C**, one file per chapter with the
path and hash in the model. Opening a chapter is as fast as in the other variants.

Before settling on C, Phase 3 has to answer what these numbers do not: an atomic import (files and rows together, a
failed import leaves nothing), what happens to a row whose file is missing or whose hash differs, sync of a
chapter, and the backup of a book as files.

### Limits

- One Mac, warm file cache, SSD; the iPhone is slower and has a smaller memory budget, so the footprint numbers
  matter more there. Not run on a device.
- `phys_footprint` growth is a process-wide counter and includes allocator behavior, so differences of 1 to 2 MB
  (A against B at `open`) are noise.
- The synthetic documents are random bytes and ordinary chapters are far below the external-storage threshold; a
  real book with very long chapters (such as "Circe") was not imported.
- The documents come from the importer at the commit checked out on `book-support`.

## Not measured

A book of 200–300 chapters is checked in Phase 3, after import can create one. The plan's storage rules address
the expected cost instead.

### Variant D: the document in a model of its own

Added after review, same machine and method. D keeps the entry's small fields in `EntryD` and the document in
`ChapterContentD`, reached through a to-one relationship with a cascade delete. A list or a hash pass fetches only
`EntryD`; the relationship stays a fault until a chapter is opened.

| Scenario | O. Henry time | O. Henry MB | Silo time | Silo MB | Synthetic time | Synthetic MB |
|---|---:|---:|---:|---:|---:|---:|
| write (open, insert, save) | 86.2 | 3.0 | 55.3 | 2.7 | | |
| list | 12.7 | 3.3 | 10.9 | 3.1 | 10.4 | 3.1 |
| hashes | 11.2 | 3.5 | 9.9 | 3.2 | 9.5 | 3.3 |
| open, median chapter | 7.7 | 2.5 | 7.1 | 2.5 | | |
| open, largest chapter | 8.2 | 2.9 | 7.7 | 2.8 | | |

C in the same run: list 12.8 / 11.4 / 10.1 ms and 3.3 / 3.1 / 3.1 MB; write 111.5 / 88.0 ms.

- D matches C for lists, hash passes and opening a chapter, with ordinary and with very large documents, and writes
  faster than C. Its documents stay in `store.sqlite`, so an import is one save, and the store and the documents
  cannot disagree.
- Anything that touches the relationship loads the document; lists and the sync manifest must not.
- The same applies to `Entry.tokens` today: word timings are an inline `Data` of about 1.1 MB per hour of audio, so
  a list or a manifest pass over generated entries loads them as A loads documents. This was not measured here.
