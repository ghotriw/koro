# Measuring the long book on an iPhone

Takes the numbers of step 6 (docs/books-library.md, "A long book") on the phone, for O. Henry's book (382 chapters). The
app logs the intervals itself: subsystem `com.koro.books`, category `books-perf`. The results then go to
`experiments/books/MEASUREMENTS.md`, section "Long book".

## What to install

1. A Release build on the phone: in Xcode choose the `Koro` scheme and your iPhone, then Product → Scheme → Edit
   Scheme… → Run → Build Configuration = **Release**, and press Run. Once the app is running, **stop the debugger (Stop)
   and close the app**. From then on open it from the Home Screen: the debugger distorts the times.
2. Put `complete_works_of_o._henry.epub` in Files on the phone (iCloud Drive or On My iPhone).
3. Best with an empty library on the phone (Settings → Erase Library), otherwise the library's numbers mix with older
   folders. **The Mac and the iPhone must run the same build** (the same state of the code, built in one tree): with
   different versions of the format, the document schema or the text projection, sync refuses with a message and its
   measurement is lost. Build Koro for the Mac from the same tree and run it with Local Sync on.
4. The phone is connected to the Mac by cable and unlocked, with auto-lock off during the measurement.

## What to press

Pause 3–5 seconds between steps, so that the log's lines do not run together. Start nothing in parallel.

1. Open Koro from the Home Screen. Wait for the library.
2. **Import.** `+` → "Import Book (EPUB)…" → choose O. Henry. Wait for the end (the "Done" banner).
3. **The library with the book.** Close Koro completely (swipe it up), open it again from the Home Screen and wait for
   the list with the book.
4. **The book's screen.** Tap the book. Wait until the screen settles.
5. **Scrolling the contents.** Scroll the list of chapters **to the very end** (a few fast swipes), then wait 5 seconds.
6. **Two chapters.** Open any chapter from the middle of the list, wait for the text and go back. Open another (better a
   long one, such as one of the last novellas). Go back.
7. Return to the library (the back button of the book's screen).
8. **Sync 1 (the book goes to the Mac).** `Sync` → turn on Local Sync → wait for "synced" on both devices. This
   transfers the whole book, and is logged too.
9. **Sync 2, without changes.** Close the Sync window, open it again and wait for "synced" once more (or turn Local Sync
   off and on). Change nothing between the syncs.

O. Henry has no speech in Release, so "with timings" is not checked on the phone: the numbers for timings come from the
Mac (`MEASUREMENTS.md`).

## How to export the log

Right after step 9, without restarting the phone. Either way works.

**Console.app.** Choose the iPhone in the sidebar, type `subsystem:com.koro.books` in the search field and press Start
(before the measurement, so that the stream runs during the steps). After the steps select all lines (⌘A) → ⌘C → paste
into a text file.

**`log collect`** (the log is already recorded; run it after the steps):

```sh
sudo log collect --device --last 20m --output ~/Desktop/koro-books.logarchive
log show ~/Desktop/koro-books.logarchive --info --signpost \
  --predicate 'subsystem == "com.koro.books"' > ~/Desktop/koro-books.txt
```

Send `koro-books.txt` (or paste the output into the conversation). The lines look like this:
`import: 1234.5 ms 382 chapters`, `book.open: … ms`, `memory chapter opened: footprint … MB, peak since launch … MB`.

The lines to expect (name: time):

- import: `import`, `import.prepare`, `import.save`, `memory before import`, `memory after import`;
- launch and library: `library.open`, `memory library shown`;
- the book's screen (when first shown, later only a signpost): `book.open` (only the screen's first appearance in its
  life on the stack), `book.order`, `book.contents`, `book.progress`, `book.resume`, `memory book screen shown`,
  `memory chapter list, last row shown`, `memory book screen left`;
- a chapter (`chapter.load` is loading the book's text and laying out the reader from the start of the task, not the time
  from the tap): `memory chapter open starts`, `chapter.load`, `booktext.build`, `memory chapter opened`;
- sync: `sync.manifest.build`, `sync.hello sent` and `sync.hello received` (bytes), `sync.merge`, `sync.afterHello`.

`sync.afterHello` counts **from the arrival of the peer's hello, not from the start of the sync** (discovery and the
connection come before it), and all peers share one interval: the first peer to reach "synced" or an error closes it. With
one Mac this is the time of the exchange after the handshake.

If `log collect` says the device was not found, use Console.app. If the log is empty: the phone must have the build with
`BooksPerf`, and Console must have "Include Info Messages" on (the Action menu).
