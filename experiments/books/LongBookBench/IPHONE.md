# Measuring the long book on an iPhone

Takes the numbers of step 6 (docs/books-library.md, "A long book") on the phone, for O. Henry's book (382 chapters). The
app logs the intervals itself: subsystem `com.koro.books`, category `books-perf`. The results then go to
`experiments/books/MEASUREMENTS.md`, section "Long book".

**Only the sync** (step 3 of docs/refactoring-plan.md): do "What to install" and then steps 1, 8 and 9. A phone that
already has a long book needs no import.

## What to install

1. A Release build on the phone: in Xcode choose the `Koro` scheme and your iPhone, then Product → Scheme → Edit
   Scheme… → Run → Build Configuration = **Release**, and press Run. Once the app is running, **stop the debugger (Stop)
   and close the app**. From then on open it from the Home Screen: the debugger distorts the times.
2. Put `complete_works_of_o._henry.epub` in Files on the phone (iCloud Drive or On My iPhone).
3. Nothing has to be erased. Other folders on the phone add to the numbers of the library and of the sync, so write down
   roughly how many entries there are. **The Mac and the iPhone must run the same build** (the same state of the code,
   built in one tree): formats change without new version numbers before the release. Both use the same folder in iCloud
   Drive (Sync → choose the folder), and **Sync Automatically is off on both** during the measurement.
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
8. **Bring both devices level.** On the phone `Sync` → Sync Now, and wait for its end. Do the same on the Mac once iCloud
   has brought the phone's files, then on the phone again. Go on when neither device says that changes are still on their
   way.
9. **Three syncs without changes.** On the phone press Sync Now three times, waiting for the end of each and 5 seconds
   more. Change nothing in between, also on the Mac.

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
- sync: `sync.merge` for each other device, `sync.manifest.build` twice or more, `sync.publish`, `sync`.

`sync.merge` and `sync.manifest.build` run on the main actor without a pause: the interface stands still that long.
`sync` is the whole run and `sync.publish` its last part, with a build inside; both also wait for files, off the main
actor. The line of `sync` ends with `complete`; after `incomplete` or `stopped` press Sync Now again. Without a
`sync.merge` line the folder has no manifest of another device, and nothing was measured.

If `log collect` says the device was not found, use Console.app. If the log is empty: the phone must have the build with
`BooksPerf`, and Console must have "Include Info Messages" on (the Action menu).
