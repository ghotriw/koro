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

## Long book

Phase 3 step 6 ([docs/books-library.md](../../docs/books-library.md#6-a-long-book)). 2026-12-19, MacBook with Apple
M2 Pro, 16 GB, macOS 27.2.1, release build, warm file cache. Book: *The Complete Works of O. Henry*, 382 chapters
(5.0 MB EPUB; 6.0 MB of chapter documents, 19 resources of 2.8 MB, 4.8 million characters), which the developer
takes as a typical large collection; it stays outside Git. Only this book was measured. **iPhone: not measured.**
The developer closed step 6 on these numbers (2026-12-19): after the fix the slowest screen is 21 ms on the Mac, and
a run by hand on the phone was not worth its time. The app keeps the `BooksPerf` signposts and log lines, so a slow
screen seen in use can be measured with [LongBookBench/IPHONE.md](LongBookBench/IPHONE.md).

Method: [LongBookBench](LongBookBench/). A release executable compiles the app's own sources from `Koro/` (the
models, `BookImportService`, `BookScreen`, `BookText`, `SyncManifest`, `SyncEngine.merge`) with the real `BookImport`
package; the only stand-in is `WordToken.remapped`, which no scenario calls. Each scenario is a separate process on a
fresh library; 5 runs, medians, `phys_footprint` growth from before the store opens. Run `swift build -c release` and
`./run.py /abs/path/book.epub` in that folder. Spread between runs is 1 to 3% (the import 734 to 762 ms).
Word timings were made synthetic: a word every 0.3 s over the chapter's projection, in two chapters of the book's
median length and its longest length, next to the same chapters without timings.

| Metric of step 6 | Mac | Note |
|---|---:|---|
| Import, time | 737 ms | reading the EPUB 370, images (19) 125, one save 215 (to "Done"). A cover is saved too. |
| Import, memory | peak +58.7 MB, after +27.1 MB | |
| Library folder list | 21.8 ms (8 store, 13 rows) | reads `ZFOLDER` and `ZENTRY`, **no `ZBOOKMANIFEST`** (SQL log), no documents |
| Book screen, one evaluation of the body | **296 ms** (21 ms after the fix, see below) | 13 entries, 1 contents, **88 row lookups, 95 progress, 94 Resume** |
| Chapter, median (11.7k characters), no timings | 1.5 ms after the store is open | fetch 0.7, load and hash-check 0.7, project 0.1 |
| Chapter, median, with timings (190 KB) | 4.9 ms | + 3.2 ms decoding the timings; footprint +0.9 MB |
| Chapter, longest (41k characters), no timings | 2.0 ms | |
| Chapter, longest, with timings (704 KB) | 13.4 ms | + 11.2 ms decoding; footprint +3.5 MB over the same chapter without |
| Book text of the whole book (continuous reader) | 252 ms, +56.8 MB | 4.8 million characters, built off the main actor |
| What the continuous reader's body computes on each evaluation | **48 ms** + 13 for the first load of `entries` | `key(for:chapters: readingOrder)` |
| Sync, no changes | 119 ms in all, 240 KB each way | manifest build 32, encode 3, decode 3, merge 42, 389 log lines on the main actor 31 |
| Hashing the incoming files, on the main actor | 24 ms for the whole book | 382 documents (6.0 MB) 21 ms, slowest 0.1 ms; 19 resources 3 ms |
| Memory after scrolling the chapter list | iPhone only | |

### Findings

1. **A sort of the chapters costs 46 ms and runs many times per screen.** `inLibraryOrder()` compares
   `($0.sortOrder, $0.createdAt, $0.id.uuidString)`: every comparison reads three properties of two `@Model`
   objects and makes two strings. Reading the keys once takes 1.5 ms and sorting them 1.0 to 1.8 ms, so the cost is
   the property access inside the comparator, about 13 µs per comparison, not the sort. It is n log n, but with a
   constant that makes 382 chapters visible. On the book screen, `bookProgress` sorts twice (`primaryChapters` and
   `placeResolution`), `resumeEntry` twice, and `sortedEntries` once more for a book without contents: 94 to 95 ms
   each for the first two. In `BookReaderView`, `BookTextBuilder.readingOrder` sorts in `init`, in `body`
   (`.task(id: key(for:chapters:readingOrder))` runs on every evaluation) and in `neighbour` and the other helpers.
   A phone is typically two to four times slower than this Mac, which would put one book-screen evaluation near a
   second and a reader body evaluation near 150 ms; unmeasured.
   *Fix, not built:* read the three keys once per element (decorate, sort, undecorate) inside `inLibraryOrder`, which
   cuts every caller; and for a book keep the order of its chapters per body instead of recomputing it for the
   progress, the Resume and the place (compute `primaryChapters` once).
2. **Each contents row walks all the chapters, so the rows together are quadratic in the chapter count by the code,
   not by this measurement.** `contentsRow` runs `folder.entries.first { $0.id == id }` for every row, and each
   access of `folder.entries` makes the array of all the book's chapters again. The first 186 rows take 47 ms and
   all 372 take 91 ms: 0.25 ms a row in both, so at 382 chapters the cost per row is flat and I could not show it
   growing; that needs a second book of another size, which was not used. It is spread over the rows as they appear,
   so it matters only if a screen builds all rows at once (whether `List` does is a question for the phone).
   *Fix, not built:* one dictionary from ID to entry per evaluation, built from `entries` once.
3. **A sync with no changes is linear and cheap on the Mac, but its log is not free.** 382 entries give 240 KB of
   manifest in each direction, 119 ms in all. `syncLog` creates a `DateFormatter`, prints and appends to an
   `@Published` array for every line, 389 lines here, 31 ms; the Sync screen redraws on each append when it is
   open. The manifest build reads about thirty properties of each entry. None of this loads a document or a
   timings blob. A first sync of a book moves 400 files: not measured here (it is Multipeer's per-file cost).
4. **Decision 5 holds.** The library's folder list reads folders and the entries' rows (for the count, 13 ms) but not
   `BookManifest`, and no document. Entry rows load whole (title, body, hashes, `sourceRefs`), so the cost of the
   list grows with the total of all chapters in the library, linearly.
5. **Decision 4 holds on the Mac.** Opening a chapter without timings is 1.5 to 2 ms; timings add the JSON decode
   (3 ms for a 2 000-word chapter, 11 ms for 7 400 words) and load with the same row, so a chapter's open cost
   follows its timings' size, about 1.5 ms and 0.5 MB per 1 000 words. Nothing else touches `tokens`.
6. **The book text is the one large allocation:** 56.8 MB for 4.8 million characters on the Mac, before the reader's
   attributed string, which this bench does not build (it needs a text view). The phone's memory after the reader
   shows the whole book is the number to read.
7. Hashing incoming files on the main actor is 24 ms for the whole book here, a file at most 0.1 ms: no reason to
   move it.

### After the fix

Same day, same machine and method, after the developer's decision to fix findings 1 and 2 (not 3).
`inLibraryOrder()` reads each element's three keys and the ID string once and sorts the plain values; the book screen
sorts the primary chapters once per evaluation of the body and passes them to the progress and Resume
(`bookProgress(in:)`, `resumeEntry(primaryChapters:)`, `placeResolution(in:)`), and the contents rows take their chapter from
a dictionary built once. The order is the same: `LibraryOrderTests` pins the tie-breaks (sort order, then creation
date, then the ID's text), and the existing tests of progress, Resume and the reading place pass.

| | Before | After |
|---|---:|---:|
| `inLibraryOrder()` of 382 chapters (`sortOnce` / `sortChapters`) | 46 ms | 3.3 ms (incl. the primary filter) |
| Book screen, one evaluation of the body | 296 ms | **21 ms** (13 of them the first load of the chapters' rows) |
| of which progress / Resume | 95 / 94 ms | 1.5 / 0.7 ms |
| of which the 372 contents rows | 91 ms | 0.5 ms (dictionary 0.5 ms to build) |
| Continuous reader, `readingOrder` per body evaluation | 48 ms | 3.3 ms |

Other scenarios did not change beyond noise (chapters 9.2 to 21.3 ms with the 7.7 to 8.1 ms store open, sync with no
changes 116 ms, import 711 ms). `BookReaderView` still sorts once in `init`, once per body evaluation and once per
`neighbour` call; at 3.3 ms each that is not worth threading a shared order through the view. The book text read
212 ms in this run against 252 ms before, which I take for noise from the machine's state, not a change.

### Limits

- The bench covers what the code does, not what SwiftUI does with it: whether `List` builds all rows (finding 2),
  how often the body is evaluated (findings 1 and 3), and the reader's text view are on the phone.
- Warm file cache, a fast SSD, a fresh process per run; one store of one book and nothing else in the library.
- Synthetic word timings, with the shape of real ones but not their size per word.
- The Mac numbers for the import contain a real cover conversion with AppKit; the iPhone uses UIKit.
