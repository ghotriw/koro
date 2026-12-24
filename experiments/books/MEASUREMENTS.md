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
fresh library; 5 runs, medians, `phys_footprint` growth from before the store opens. Run `swift build -c release -Xswiftc -enable-testing` and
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

**2026-12-23, after peer sync was replaced by the iCloud Drive folder** (same Mac, book and method; the bench has stand-ins
for the speech engines and the queue now, which no scenario calls): sync with no changes 134 ms in all, 257 KB. Manifest
build 39, encode 4, decode 3, merge 72, 5 log lines 7: a record in sync is no longer logged. The merge and the build run
on the main actor, and a sync builds the manifest twice. The other scenarios are within about
10% of the table, and the book text of the whole book is faster: 206 ms.

**The same sync on an iPhone, 2026-12-23** (commit `79840e5`, Release, run in LiveContainer, one other device, 425 entries
of which 382 are the long book). Four syncs with no changes, from the app's own log: manifest build 39 to 46 ms, merge 56,
second build 36. They follow each other on the main actor within about 160 ms. The whole sync took 0.36 s three times and
2.0 s the first time, the rest being files read off the main actor. Importing the book took 0.77 s (prepare 543 ms, save
227), with a footprint of 77 MB after it and a peak of 89.

Nothing was changed for it: that is short enough for work that runs once per sync. It grows with the number of entries, so
measure again if a library of several long books feels slow.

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

## Phase 4b device check

2026-12-20, physical iPhone 14 Pro, iOS 27.2.1, wired, Debug build launched without the debugger.
The temporary Koro launch action bypassed the library and used the local model packs, Kokoro af_heart and
Phonon Alfie at synthesis speed 1. Kokoro ran without the hybrid generator. The two GPU configurations
(flexible program and decoder HAR post) requested CPU and Neural Engine instead. This measures that
configuration, without identifying the compute unit that actually executed each operation.

### Synthesis and first sound

The timer starts before synthesis, includes CAF writing and playback startup, and stops when the queue
player's clock reaches the first sample above 0.003 absolute amplitude. For a jump it stops 10 ms into
playback after seeking to a word near the middle of a newly rendered piece. No other inference was in
flight. These are software estimates with an active audio session, without measuring speaker output.
Cold means a fresh engine object. Compiled models and system caches can survive an unload.

On the first installation a 136-character opening took 19.63 s for Kokoro (17.14 s synthesis) and
11.08 s for Phonon (10.38 s synthesis). The following 138 characters took 1.24 and 1.10 s respectively.
Even after one successful render, switching to 45 characters took Kokoro 15.45 s. A warm voice alone
does not guarantee a warm model for every input length. The run did not isolate compilation from loading.

A second installation tested different sentence groups near each limit. Each row is one fresh voice
followed by a warm call and a jump. One observation per cell, in seconds. The session reported
163 ms of output latency at launch versus 18 ms in the first run. Do not compare the two runs as if
the output route and cache state were controlled.

| Engine | Limit | Actual characters (cold / warm / jump) | Cold | Warm | Jump |
|---|---:|---|---:|---:|---:|
| Kokoro | 150 | 136 / 137 / 122 | 16.21 | 1.24 | 5.28 |
| Kokoro | 200 | 200 / 186 / 186 | 12.19 | 1.50 | 1.18 |
| Kokoro | 400 | 398 / 355 / 385 | 13.95 | 2.40 | 1.90 |
| Phonon | 150 | 136 / 137 / 122 | 10.99 | 1.04 | 0.86 |
| Phonon | 200 | 200 / 186 / 186 | 2.02 | 1.15 | 1.01 |
| Phonon | 400 | 398 / 355 / 385 | 2.39 | 1.45 | 1.37 |

Start with 200 characters for both. It leaves more startup margin than 400 and reduces the number of
joins compared with 150. No limit met the cold target consistently. Test preparation on opening the
reader and the cost of first use of different model shapes before promising two seconds.

### Piece boundaries

One English passage, split by the app's sentence splitter. Durations in seconds, with the reference
rendered by the existing whole-entry calls. Pauses combine adjacent 10 ms windows below 0.005 RMS
at the end and start of successive CAFs, before playback.

| Voice | Reference | 150 | 200 | 400 | Pause at joins |
|---|---:|---:|---:|---:|---:|
| af_heart | 42.38 | 42.70 | 42.48 | 42.38 | 780–860 ms |
| Alfie | 37.20 | 37.36 | 37.20 | 37.20 | 710–810 ms |

Listening to sample joins from each size revealed sentence pauses but no clipped words or obvious
clicks. These samples cannot establish the same result for dialogue, long sentences or other voices.

### Player timing

Split one continuous Phonon recording into six one-second CAFs, then three five-second CAFs.
Prequeue all items or schedule all files on one node through AVAudioUnitTimePitch at its default
settings apart from rate. Measure wall time between changes of the queue's current item or crossings
of the corresponding player-node sample positions. Exclude startup and the final transition to nil.
Numbers are seconds per file, averaged over four interior intervals for 1 s and one for 5 s.

| Rate | Expected (1 s / 5 s) | AVQueuePlayer | AVAudioEngine |
|---|---|---|---|
| 1× | 1.000 / 5.000 | 0.981 / 5.000 | 0.998 / 4.990 |
| 1.5× | 0.667 / 3.333 | 0.949 / 3.520 | 0.666 / 3.325 |
| 2× | 0.500 / 2.500 | 0.774 / 2.689 | 0.498 / 2.495 |

Choose AVAudioEngine for the prototype. The queue showed extra elapsed time at both higher rates,
even though the five-second test reported the requested rate at each transition. The clocks measure
different stages of playback. This does not establish the duration of audible silence. A matched
listening comparison of accelerated device output against a single AVPlayer file remains open.

### Locked screen, continuous synthesis

The same wired iPhone played a recorded speech loop through AVAudioPlayer. After the screen locked,
Koro loaded each engine in the background and repeatedly rendered the passage with a 200-character
limit, overwriting one scratch CAF. Both runs finished without an error. All 114 Kokoro and 115 Phonon
samples reported background state and active playback. The device required a passcode at each lock
check. Throughput includes engine loading and file writes.

| Engine | Wall time | First CAF | Pieces | Audio generated | Real-time multiple |
|---|---:|---:|---:|---:|---:|
| Kokoro | 1,200.03 s | 17.24 s | 1,602 | 13,609.63 s | 11.34× |
| Phonon | 1,200.01 s | 12.42 s | 1,460 | 10,862.40 s | 9.05× |

Kokoro first reported fair thermal state at 99 s and serious at 371 s. All subsequent samples,
including the entire Phonon run, were serious. No critical reading. Phonon started on a hot phone,
so the run cannot isolate its thermal cost. Continuous synthesis stresses the phone more than filling
a lead and resting. Battery drain was not measured.

No Kokoro model failed on the tested path. The run did not trace CPU fallback or test reuse of
foreground-loaded models across lock. The loop was independent of synthesis, so the two-hour
end-to-end test across chapters remains necessary.

Update 2026-12-22: the developer checked the app's own speech on the fly with the screen locked and reports that it
works. This was a check by hand: engine, duration, thermal state and battery were not recorded.

## Direct playback of existing synthesis buffers

2026-12-21, iPhone 14 Pro, foreground Release build, no debugger. Same 4,896-word chapter
(26,568 UTF-16 units) as Phase 0. A temporary launch action called TTSService.makeAudio at speed 1.
After each normal CAF write it scheduled that same PCM buffer on AVAudioPlayerNode. No extra text
splitting or change to model selection. Each engine ran twice in the same process, with its voice
still loaded for the repeat. Existing disk caches were left in place.

| Engine and voice | Run | First PCM (s) | First word timing (s) | Speech onset (s) |
|---|---|---:|---:|---:|
| Kokoro af_heart | First | 15.874 | 15.878 | 16.287 |
| Kokoro af_heart | Repeat | 0.134 | 0.143 | 0.553 |
| Phonon Alfie | First | 10.502 | 10.587 | 10.748 |
| Phonon Alfie | Repeat | 0.412 | 0.501 | 0.656 |

Elapsed from before projection access and audio activation. Onset is the first observed player-node
position past a sample above 0.003 absolute amplitude, excluding about 18 ms reported output latency.
The first buffers contained 1.825 s and 0.080 s of audio respectively. Phonon's first word is the
raw callback, before final mapping to text. Both engines supplied timing before onset in this sample.

The probe cancelled generation after onset and the first timing. One observation per cell, with a
short opening in Kokoro. This checks startup only. It does not establish latency for other openings,
seeking, continuous highlighting or final file equivalence. Loading and compilation were not separated.

## Phase 4b step 1 — model startup on iPhone

2026-12-21, iPhone 14 Pro, iOS 27.2.1, foreground Release launches via devicectl, no debugger.
Same voices, speed, chapter, CAF callbacks, player and onset threshold as above. Stop after onset
and a word callback. No change to splitting, placement or inference settings. The temporary Koro
action read the device's experimental pack copies, with a fresh directory for Kokoro's compiled
bundles and a separate copy of Phonon's sources for its adjacent cache. No clearing of system
caches. Cold means no app-owned compiled files for that engine. A process restart kept the app
installed. Times start at the request, including projection and audio activation, excluding app
launch and staging the test files. Each cell is an observation, not a percentile.

### Where the time went

| State, same 4,896-word chapter | Kokoro PCM / onset (s) | Phonon PCM / onset (s) |
|---|---:|---:|
| Empty cache | 15.875 / 16.305 | 10.159 / 10.409 |
| Same engine, repeat | 0.206 / 0.643 | 0.388 / 0.641 |
| Unload, then load in same process | 0.867 / 1.309 | 1.209 / 1.461 |
| Relaunch, first request | 0.923 / 1.355 | 1.229 / 1.471 |
| Relaunch, repeat | 0.235 / 0.664 | 0.394 / 0.641 |
| Relaunch, unload and reload | 0.866 / 1.291 | 1.270 / 1.525 |

Kokoro's first buffer used duration t128 and the 3 s folded poly generator. The first 67 ms
covered projection and audio startup, then 25 ms to voice setup including engine and text splitting,
11 ms for the voice file and BART, 289 ms for EnglishG2P. Voice/pipeline construction took 1.052 s,
including 1.045 s compiling decoder-pre and generator. Output setup and tokenizing the first piece
took another 9 ms. From entry into render to PCM, 14.420 s elapsed.

| Kokoro first-use Core ML calls | Compile (s) | Open compiled model (s) |
|---|---:|---:|
| Duration front + back | 0.152 | 4.204 |
| F0 front + back | 0.076 | 0.809 |
| Decoder-pre | 0.181 | 1.100 |
| Folded generator | 0.864 | 7.971 |
| Total | 1.273 | 14.084 |

That leaves about 108 ms inside render for predictions, Swift work and delivery. Another 430 ms
to onset includes 357 ms of leading samples. On relaunch there were no compile calls and the same
six opens took 386 ms. The expensive work is inside Core ML's first open. The trace cannot
distinguish device specialization, cache I/O and other internal work, or guarantee cache retention.

Phonon's audio setup finished at 61 ms. Flow and Mimi began compiling at 83 and 76 ms and took
273 and 115 ms respectively, overlapping. Flow opened step, prefill_32, prefill_64 and prefill
in sequence (2.565 + 2.002 + 2.127 + 2.392 s). Mimi opened its three functions in parallel
with Flow (0.188 + 0.127 + 2.535 s). The final Flow open ended at 9.445 s. Engine load returned
at 9.792 s, including initial conditioning and internal warm-up. Setting Alfie, duration and
opening output took 326 ms, then 41 ms from speak through text processing and inference to PCM,
250 ms more to onset. Even on repeat, setting up the voice/output took 338 ms. Phonon has no
separate Koro G2P stage. These are new traces reproducing the earlier scale of delay. The old
runs had no per-call trace to establish their exact cache state.

### Compilation alone and first predictions

A second Release build timed prediction calls on the returned model instances. In another
empty directory it compiled the active packages sequentially via Core ML, moving the results
to the same names the existing loaders consume. The timed synthesis then used the normal
loaders. No further compilation occurred in those requests.

| Engine | Precompile (s) | Logical .mlmodelc MiB | First PCM / onset for five words (s) | Repeat onset (s) |
|---|---:|---:|---:|---:|
| Kokoro, 17 packages, poly on this phone | 1.869 | 303.4 | 14.669 / 15.037 | 0.529 |
| Phonon, two packages | 0.362 | 113.5 | 10.454 / 10.662 | 0.632 |

Kokoro's first six predictions took 7.0 + 5.9 ms (duration), 1.6 + 1.8 ms (F0),
3.7 ms (decoder-pre) and 68.0 ms (generator), about 88 ms total. For the first 10 s
request the previously unused duration t256 pair alone took 4.620 s to open. The first
use of another size can involve both a duration change and a generator change.

Phonon already ran the three Mimi functions (13, 8, 6 ms), 125 Flow step predictions
(324 ms) and all three prefill functions (3.9, 4.3, 10.6 ms) during load. Calling setVoice
for Alfie ran another 125 steps (323 ms). The first actual prefill_32 started about 4 ms
after the speak marker and took 3.7 ms. This bounds the initial text work in this short
example. The remaining time to PCM includes decode and delivery. The normal load API
does not expose a mode without internal inference or selective prefill loading.

The second build also reopened the first build's Phonon cache. Even with zero compile calls,
preparation took 10.093 s. A new build, install and intervening runs are confounded here.
Do not rely on the fast reopen surviving an update.

### Size changes during synthesis

Inputs were unmodified word prefixes from the prose following the chapter heading and longer
sentences from the same O. Henry collection. Lengths below identify test cases, not a rule for
selecting models. The traces record actual functions. Within each column the engine stayed
loaded, proceeding down the table with two requests per row. Times are seconds to onset.

| Kokoro bucket, prefix | First / repeat after compile only | First / repeat on relaunch with prior use |
|---|---:|---:|
| 3 s, 5 words | 15.037 / 0.529 | 1.231 / 0.619 |
| 7 s, 12 words | 11.772 / 0.549 | 3.299 / 0.591 |
| 10 s, 32 words | 16.782 / 0.571 | 3.405 / 0.551 |
| 15 s, 46 words | 13.029 / 0.699 | 3.475 / 0.657 |

The relaunch column uses the first build's size sweep, with two additional 21-word requests
in the 7 s bucket. Its preceding first use of 7, 10 and 15 s with lazy compilation took
11.964, 16.273 and 12.236 s. Returning to 3 s on the same engine took 0.551 s on relaunch.
The compiled set grew from 163.1 MiB for the opening alone to 287.3 MiB through 15 s.
The hybrid generator opened 53 functions in parallel for each new geometry (r3, r4, r6).
Their summed CPU-facing call durations overstate elapsed time. The pipeline holds one
hybrid geometry and can reuse a larger one for smaller inputs. The 3 s folded path is separate.

| Phonon function | First / repeat after compile only | First / repeat after load ahead |
|---|---:|---:|
| prefill_32, 5 words | 10.662 / 0.632 | 0.623 / 0.692 |
| prefill_64, 32 words | 0.654 / 0.618 | 0.700 / 0.642 |
| prefill, 200 rows, long sentence | 0.605 / 0.612 | 0.596 / 0.597 |

The 10.662 s includes loading the whole engine. After load, changing prefill had no
multi-second penalty. Returning to the original chapter used prefill_32 first (0.640 s).

### What book openings actually requested

39 prose sections from the local Complete Works of O. Henry EPUB (section numbers 10–50
with more than ten nonempty paragraphs, 1,002–6,023 whitespace-separated words each).
Paragraph text passed through Entry and makeAudio. One process per engine, no explicit
preload, previously opened disk cache. Count the first selected function per section and
all selections observed through cancellation, including work already in flight. For
Phonon these counts exclude engine initialization. The two extra sentence probes are excluded.

| Engine | Size | First of 39 | All observed near start | Median onset by first size (s) |
|---|---:|---:|---:|---:|
| Kokoro | 3 | 1 | 1 | 1.265 |
| | 7 | 11 | 18 | 0.750 |
| | 10 | 8 | 18 | 0.768 |
| | 15 | 15 | 45 | 0.790 |
| | 30 | 4 | 9 | 0.843 |
| Phonon | 32 | 15 | 26 | 0.659 |
| | 64 | 21 | 46 | 0.642 |
| | 200 | 3 | 9 | 0.537 |

The first Kokoro section began in 7 s (3.666 s to onset) and reached 30 s in its third
piece. The large hybrid then served smaller requests. This biases subsequent numbers toward
a warm, memory-heavy state. Peak footprint was 919 MiB, falling to 185 MiB after release.
Phonon's first section took 1.661 s to onset, peak 142 MiB, ending at 37 MiB. This is a
sample of openings in one collection. Counts after the first buffer depend on scheduling,
not a frequency estimate for whole chapters. The earlier single heading was atypically short.

### Load ahead, trial inference and memory

Kokoro preparation created the voice and G2P, opened both duration pairs and called
prepareForBucket in the order shown. Phonon preparation called the normal load without
a test utterance. Each row below is a separate process with previously used files and no
explicit compilation. Memory is process phys_footprint in MiB, sampled before preparation,
at return, at the process lifetime peak (TASK_VM_INFO) and about 0.5 s after unload. Peaks
include the subsequent requests. Allocators and framework caches can remain resident.
Logical bundle sizes above exclude source packs, system caches and filesystem sharing.

| Preparation order | Prep (s) | Before / ready / peak / released (MiB) | First onset per tested size in request order (s) |
|---|---:|---:|---|
| Kokoro 3, 15 | 3.465 | 15 / 150 / 571 / 52 | 3 → 0.534, 10 → 0.700 |
| Kokoro 7, 15 | 6.515 | 16 / 96 / 530 / 114 | 7 → 0.707, 15 → 0.637, 10 → 0.718, 3 → 0.846 |
| Kokoro 15, 10, 7, 3 | 4.902 | 16 / 151 / 584 / 168 | 3 → 0.578, 7 → 0.614, 10 → 0.615, 15 → 0.683 |
| Kokoro 30, 15, 10, 7, 3 | 3.748 | 16 / 150 / 963 / 227 | 3 → 0.531, 7 → 0.764, 10 → 0.720, 15 → 0.819, 30 → 0.791 |
| Phonon | 0.973 | 15 / 126 / 137 / 35 | short opening → 0.619 |

The two descending runs each opened only one set of 53 hybrid functions. Ascending through
all five sizes opened four sets, taking 21.092 s with 30 s still new, and 33.087 s in a
different build with zero explicit compilation but some slow opens. These are different cache
histories. The function counts explain why to go largest needed first. The single times do
not establish that preparing five sizes is faster than four. In the original empty-cache
chapter processes, before / first PCM / peak / final release were 14 / 150 / 161 / 131 MiB
for Kokoro and 15 / 112 / 131 / 43 for Phonon, including the reload cycle.

**Cost of omitting 30 s.** A 2,767-word section began with 245 input IDs and 15.15 s of
audio, crossing the boundary by just 150 ms. After preparing 15, 10, 7, 3 and using them,
the following requests hit the 30 s path.

| State | Prep (s) | First 30 s PCM / onset (s) | Repeat onset (s) | Peak MiB |
|---|---:|---:|---:|---:|
| Changed build, existing compiled files | 37.005 | 13.728 / 14.101 | 0.764 | 951 |
| Relaunch, same sequence | 3.799 | 3.273 / 3.645 | 0.745 | 1,009 |
| Relaunch, 30 s prepared first | 3.748 | 0.387 / 0.791 | 0.775 | 963 |

The missing size can stall a refill even if the first sound was fast. On the changed build,
15 s itself started in 0.728 s after preparation. A trial utterance on that loaded path
would have moved the next start to 0.679 s. With all sizes loaded descending, first versus
repeat at 7 s was 0.764 versus 0.699 s, but footprint jumped from 162 to 826 MiB on first
hybrid use. A real utterance followed by the identical request is the trial-inference
comparison. It includes text and audio overhead and does not isolate a synthetic zero input.
Neither engine needed an extra utterance to meet the target once loaded.

### Recommendation for decision 13

- **Kokoro.** Compile the active set once if space permits. To absorb the one-time open cost,
  also open the functions ahead of demand in the final cache location, then release them.
  Recheck readiness after updates. When a book needs speech, prepare the selected voice,
  both duration sizes and the likely first pieces. Prefer actual duration selection when
  available. Otherwise start with 15, 10, 7, 3 in that order (35/39 first buffers), with no
  dummy utterance. If the opening or near lookahead needs 30, prepare 30 first. On a short
  known opening the folded 3 s path alone can be much cheaper. Avoid routinely committing
  nearly 1 GiB to cover rare transitions. A strict no-stall policy needs the largest required
  geometry ready before playback or enough buffered audio to cover the switch. Preparing
  a smaller set cannot guarantee that. Test lookahead and memory pressure before committing
  to a policy.
- **Phonon.** Load the complete engine once after pack installation when feasible, allowing
  its built-in conditioning and predictions to finish, then release it. On a normal reopen,
  on-demand load already met 2 s here. Preload on opening a book with imminent playback for
  a margin, retain just this engine while needed, and skip extra trial speech. A future
  investigation could measure avoiding redundant voice conditioning with identical settings.
- **Both.** Only count on sub-second Play after preparation has actually finished. A user
  pressing Play immediately after installation or cache loss can still wait many seconds.
  Expose preparation progress in that case. These foreground tests do not establish latency
  while locked, under memory pressure, at arbitrary seeks or during simultaneous background
  work. No persistent warm-up or streaming changes were made.

## Phase 4b step 2 — native refill boundaries on iPhone

2026-12-21, physical iPhone 14 Pro, foreground Release launch via devicectl, no debugger.
A temporary Koro action called `TTSService.stream` with the experimental pack copies at speed 1.
The consumer counted frames at 24 kHz, starting with zero lead and then simulating 60 s left
before each refill at 1×. No playback or waiting between calls. The first request included
engine loading. Each refill started a new synthesis request on the retained engine.
Times below run from the call to the first PCM callback. A separate onset check timed the
first callback containing a sample above 0.003 absolute amplitude. Neither measures speaker latency.

| Voice | Initial PCM / onset (s) | Refill PCM (s), in order | Refill onset (s) | Audio per call (s) |
|---|---|---|---|---|
| Kokoro af_heart | 14.532 / 14.532 | 0.324, 0.315, 0.302 | 0.324, 0.315, 0.302 | 124.55, 63.25, 63.75, 35.80 |
| Phonon Alfie | 10.026 / 10.045 | 0.340, 0.337 | 0.359, 0.357 | 139.84, 60.88, 19.52 |

The input began with “An old café.” followed by “Before dawn the boat arrived.” in curly quotes,
then 67 repetitions of “the green boat sailed across the quiet river before the sun came up ”
and “and disappeared.” Start at the first “boat”. Both began at the opening quote (UTF-16 offset 13).
Kokoro returned at 2008, 3024, 4044 and 4617. Phonon returned at 2898, 4185 and 4617.
Across 20 Kokoro passes and 9 Phonon groups the ranges were contiguous, each frame end agreed
with accumulated PCM, and each word range lay inside its group. Reading those ranges back,
lowercasing and splitting on nonletters gave exactly the expected word sequence for both engines.
This checks the text and timings, without evaluating pronunciation, intonation or audible joins.
Phonon's first fill exceeded the target by 19.84 s while finishing a native group. These are single
observations with working source maps. Without a map Phonon may report only the end of the input.

## Phase 4b step 3b — PlaybackSession on iPhone

2026-12-21, iPhone 14 Pro, foreground Debug test hosted by Koro. A temporary test used
an in-memory book, the experimental pack copies and real TTSService synthesis through
PlaybackSession. It requested “boat” at UTF-16 offset 29 in a short chapter starting
“An old café. Before dawn the boat arrived.” Both synthesis and playback were at 1×.
Each row is one run, including engine setup. The time is to the session reporting ready,
not acoustic latency.

| Voice | Play to ready | Initial offset | PCM frames at pause | Frames after resume |
|---|---:|---:|---:|---:|
| Kokoro af_heart | 16.140 s | 29 | 39,640 | 44,760 |
| Phonon Alfie | 10.287 s | 29 | 31,480 | 36,600 |

The test paused after 450 ms, waited for SpeechWork to go idle, resumed the same stream,
then sampled the cursor after it advanced by at least 4,800 frames. Both reached offset
34 and had zero persistent jobs. This check did not exercise the reader UI, model downloads,
long-chapter refills or background playback.

## Phase 4b step 3c — Stream seeking and highlighting

2026-12-21, iPhone 14 Pro, Debug. The temporary test used the same text, voices and
experimental model copies as step 3b. The regular model directory had no usable Kokoro
pack on this device. One run per engine with the experimental copies gave these results.

| Voice | Play to ready | Highlight offset | PCM frames at pause | Frames after resume |
|---|---:|---:|---:|---:|
| Kokoro af_heart | 15.995 s | 29 | 38,617 | 43,737 |
| Phonon Alfie | 10.596 s | 29 | 29,944 | 36,088 |

For both voices the test skipped forward one second in the same stream, sought back to
“boat”, checked the view model’s highlight range and the saved text offset (29) with no
saved seconds, then paused and resumed. The reader and system Now Playing UI were not
visually checked.

## Phase 4b step 3d — Preparing the next chapter

2026-12-21, iPhone 14 Pro, foreground Debug, 1×. A temporary in-memory book played a
27-second local CAF of silence, the step 3c chapter from “boat”, another short spoken
chapter and a one-second local CAF. Each engine used the same experimental pack copies
as in 3c. The test let the chapters end naturally and checked that playback reused both
prepared speech instances and the prepared final player item. The queue had no jobs.

| Voice | First speech buffer committed | First stream playing | Second stream playing | Final file advancing |
|---|---:|---:|---:|---:|
| Kokoro af_heart | 15.881 s | 27.359 s | 34.361 s | 38.739 s |
| Phonon Alfie | 10.041 s | 27.297 s | 33.783 s | 37.910 s |

Each column gives elapsed wall time from the first Play in one run per voice. The test
polled playback state. It did not record acoustic gaps or test a locked screen.
