# Phase 2a: the library and the screens

In work, begun 27 December 2026. The rules come from `KoroLibrary` of koro-swift; what is said here is where this library
differs, and what was measured.

## Done

- `koro-library`: folders, books, entries, notes, places, covers, deletion, import, what an edit does, and audio with its
  timings. 89 tests.
- The interface for both apps in `koro-ffi`, tried from Swift 6 on a Mac and from Kotlin.
- `koro-cli library FOLDER [add FILE...]`, which fills and lists a library.
- Android: the list, the import, and the reader with selection and notes. The test app of phase 0 is the module `probe`.

## Still to do

- **Koro on the Redmi 10C.** The core was measured there, the app was not: the phone asks on its screen before it installs.
- Apple: library, book screen, reader and notes on the new core.
- Android: contents, links and notes that open, editing, folders. Its list of notes is not shown yet.
- The phase's check: import, read, close and reopen at the same place on three systems.
- Speech and alignment on the Redmi by ear, left over from phase 0.

What to look at on the Redmi: scrolling through the largest book, a book with many pictures, a selection over several
screens, closing the app right after a fling, and opening it after it was killed. How it performs there is not known yet.

## Rules learned here

- **One library for each folder.** Opening removes files that nothing names, and an import writes its files before the store
  names them, so a second `Library` would take them away. It gets `InUse`, in the same process and in another one. On iOS
  only the process itself is watched: the system can end an app that holds a file lock while it is suspended.
- **The app is called only on the stack of its own thread.** Android compares the stack with that of the thread. An import
  that called from a larger stack was cancelled or not as the addresses fell. The deep part has a thread of its own now.
- **A file that is given to the library stays where it was until the change is stored.** It can be the only copy.
- **No number without a value is stored.** JSON writes NaN as nothing, and the record could not be read again.
- **The last thing the user did holds.** A new place is dated after the old one, also within one millisecond.
- **A player names the audio its seconds are of.** What it still says of audio that was replaced is refused.
- **A deletion names what the user agreed to** by `Folder.members`, which stands for the very entries. Counts can stay the
  same while one entry goes and another comes.
- **Changes from the Android app go one after another,** and a reader opens after them. Otherwise an older place could be
  stored last.
- **A picture is read no larger than it is shown.** Android refuses to draw one of 100 MB.
- **A paragraph is laid out whole.** One of a million characters stopped the app for seconds, so those over 6,000 are shown
  in pieces. The longest in the 39 books has 2,827.

## Where the library differs from koro-swift

| koro-swift | Here | Why |
|---|---|---|
| Files in fixed folders | In a folder named by the store's ID | A new store never takes the audio of a lost one for files that nothing names |
| An import is staged and renamed after the save | It is written to the book's own folder before the save | There is no state "saved but not renamed". What an ended app leaves is removed at the next launch |
| A record of the store's format in a file beside it | In the store itself, made in one transaction | They cannot come apart |
| Values with parts in several columns (place, audio, order) | One JSON value each | Their parts cannot come apart |
| Seconds that do not name their audio | Always named | There are no older libraries |
| A quote is found by canonical equivalence | Unit by unit | The quote is cut from the same text |
| The caller says what a note quotes | The library cuts it from the text | It cannot differ from its range |

The rules for a sync are kept from the start: versions, dates of their own, tombstones with the folder something went with.
The merge itself is phase 2b.

## After a crash

A test process is killed after the files are written, before the commit and after it, during an import, a new cover, new
audio and a deletion. The next launch finds the old state or the new one, and no file that nothing names. A write that
fails, as on a full disk, leaves the library whole. The loss of power is not tested; files and the store are synced to the
disk before a replaced file is deleted.

## Measured

39 real books in one library: 2,232 chapters, imported in 2.8 s on a Mac. Opening it and listing its folders takes 2 ms.

The largest book has 4.8 million characters, 382 chapters and 21,380 blocks:

| | Mac | Redmi 10C | Emulator, in the app |
|---|---:|---:|---:|
| Import | 0.24 s | 0.77 s | 1.9 s |
| The text of the whole book | 17 ms, on several threads | 0.13 s | 0.15 s |

- The figures for the Redmi are those of the core, run from a shell. The import in the app was measured before the change
  below, and includes the copy of the file and the cover.
- **More threads made it slower.** The book took 0.8 s on the eight cores of the Redmi and takes 0.13 s on one thread:
  they waited for each other's memory. A document was also parsed twice.
- In the emulator the app takes 83 MB with the book open. Of 238 frames of fast scrolling 5 were late.

## The reader on Android

A list of paragraphs, laid out only where they are seen, so a jump to any place is exact and no height is guessed. The
thumb at the edge moves through the text, not through pixels. Compose keeps a selection only of what is on the screen,
so the reader has its own: a range of the whole text, of which each paragraph draws its part.
