# Phase 2: the library, the screens and the merge

In work, begun 27 December 2026. The rules come from `KoroLibrary` of koro-swift; what is said here is where this library
differs, and what was measured.

## Done

- `koro-library`: folders, books, entries, notes, places, covers, deletion, import, what an edit does, and audio with its
  timings. 182 tests, with those of the merge.
- The interface for both apps in `koro-ffi`, tried from Swift 6 on a Mac and from Kotlin.
- `koro-cli library FOLDER [add FILE...]`, which fills and lists a library.
- Apple, one app for iPhone and Mac: the library as its covers, folders with their properties, moving and deletion,
  the book screen, the reader, notes, and an editor for entries. `scripts/build-apple.sh macos` builds the core and the app.
  `scripts/test-apple.sh` tests it.
- The check of the phase on an iPhone simulator, as a test: the largest book is imported, read, closed after the app was
  ended, and opened again on the very same line; and an edit moves the line under a note with its word.
- Android: the list, the import, the book screen with its contents, and the reader with selection, links, footnotes, its
  chapters and the notes of the book. `scripts/build-android.sh` builds the core and the app. The phase 0 app is `probe`.

## Still to do

By hand, on the devices. The app is on the iPhone, the Mac and the Redmi 10C:

- **The check of the phase:** import, read, close, open again at the same place. The simulator of the iPhone does it as a
  test, and on the Redmi the user saw on 27 December 2026 that the place is kept and that it feels quick. Not done yet on the
  iPhone itself and on the Mac.
- **Mac:** selection, notes, dragging a file into the window, several windows at once.
- **Redmi:** the largest book, a book with many pictures, a selection over several screens, closing the app right after a
  fling. Nothing was measured in the app there.
- **VoiceOver and the keyboard of an iPad** (see below), by someone who uses VoiceOver, before a release.
- Speech and alignment on the Redmi by ear, left over from phase 0.

Not done in Android: folders (making, changing, moving, deleting), writing and editing entries, and the notes of the whole
library. The plan asks for none of them in phase 2; they come in phase 4 (4d in `phase-4.md`).

Known, and left for now:

- On the Mac, scrolling up in a very long book may stall for a moment, as it did on the iPhone. Not measured by hand.
- Every saved place reads the list of folders again, in both apps. It is cheap; to be looked at again with audio, in phase 3.
- **A place that could not be saved** is tried again on Android at the next occasion. The Apple reader only says so, and
  saves the next place the user reads to. To be made one rule, in the core, with the events of phase 3.
- Once a test of the interface let go of the scroll bar and the app did not notice, so the place was not saved. XCUITest had
  stopped the app for seconds at the time. It did not come again, and the cause is not proven.

## The merge (phase 2b)

`Library::merge` takes the `Manifest` of another device: its records, without what is true on that device alone. The rules
are those of `docs/icloud-sync.md` in koro-swift. Its `SyncConvergenceTests` came first (`tests/convergence.rs`): three
devices change a library apart and sync in every order. `tests/merge.rs` has what one device takes from another: texts,
audio, covers and books, some of them late, damaged or missing.

- **The records are one change of the library, and nothing is remembered between two merges.** The caller gives a place where
  objects are looked for by their hash (`Objects`), and gets back what was not there (`Need`). Once more has arrived it
  merges again. koro-swift kept half-arrived records in memory and had to compare them again with what the user did meanwhile.
- **Audio follows in changes of its own,** 16 files at a time, copied and checked with no lock held. A file that cannot be
  copied, as on a full disk, is needed again and holds back nothing else.
- **Of an entry the version counts last.** The later text wins, then the later date. koro-swift compared the version, which stays
  high when an older record takes a newer text: that record then won over the audio made for the text, and deleted it.
- **A recording that goes with neither the text nor the recording of the other device blocks that entry.** The merge names it
  (`Merged::blocked`), and its notes come all the same. The app has to say it, in phase 5.
- **A quote that is in a text twice is never guessed,** not even where it was before. A note moves over the edits that are
  known, and else waits without a place until the device that made the edit has told of it.
- **An edit is applied only from the text it began with to the one it led to** (`TextEdit::to`). An entry that was deleted and
  came back has another text than the last edit made.
- **The objects are looked for before the change,** with no lock held: the app finds them, may take its time and may use the
  library.
- **A record is taken with all it needs or stays as it was,** and holds back no other. Only audio that is missing here
  can come later, and a book is taken whole.
- **It waits for no screen.** Screens show copies, and an editor keeps what is being written.
- **The place and the notes move with a text that comes,** as with an edit made here, also in an open reader.
- **The place of a note is taken apart from its comment.** One made in the very text that is here is exact, whichever comment
  is the later one. koro-swift took both together, and a quote that is in the text twice could go to the wrong one.
- **Covers and audio count between records of one version and moment,** by their hashes. In koro-swift each device kept its own.
- **A recording that was deleted goes everywhere,** whichever text is the later one. koro-swift only noted the deletion when its
  own record was later, and kept the recording. From then on both devices refused each other's copy for ever.
- **What comes is stored as it came.** Timings that were read and written anew had another hash, and a third device refused
  them. Numbers are read exactly (`float_roundtrip`).
- **How it is tested.** Written cases say what each rule does. Random histories look for what nobody thought of:
  `any_changes_on_two_devices…` for folders, `any_changes_of_fields…` for everything in an entry and a book, with objects that
  are late, missing or damaged, deletions and restarts. In the end all devices have to say the same of every field, and after
  every merge each library has to be sound: texts, timings, audio and covers with their hashes, notes on their words, no file
  that nothing names. Devices can also agree on a loss, so `audio_made_for_the_last_text…` says what has to be there.
  Mistakes put back on purpose are nearly all found by the written cases, and only some by the random ones: a new rule needs a case.
- **Of one moment the greater value holds,** for all values with a date. Two devices whose clocks once ran ahead can give two
  changes the same one, and each would have kept its own.
- **Known, as in koro-swift:** one device deletes a folder with an entry, another moves that entry into a folder that is
  deleted too, and the first folder stays. Then it depends on who syncs first whether the copy of a third device brings
  the entry back. All devices still end with the same library, and what nobody deleted is never lost. In 672 random runs, in every
  order, this was the only difference.
- **Measured on a Mac:** 39 books with 2,232 chapters are taken in 2.4 s, and compared again in 22 ms.

The backup test of that suite, the manifest as a file, publication, iCloud and the screen belong to phase 5. So do the
fetching of objects, and the questions what is news to another device and what to keep of a lost library.

## Reader appearance

Android and Apple keep a fixed sample from the reading line above scrolling controls. The sheet opens at full
height on iOS. Changes to the font, size and spacing affect only the sample until the sheet closes. Done and
dismissal both apply the draft in one step, so dragging a slider never lays out the book.

Android keeps the style on the device. Before applying a change, the reader takes the current place. Once the new
layout is ready, it restores that place or follows the word playback has reached in the meantime, and reports
neither as a user scroll.

Android saves the open sheet, draft and sample in instance state. Restoring the sheet keeps the same passage
even if playback has moved on.

Apple reports any pending scroll and takes the sample from the text view, which can stay in place while the
sound goes on. The sample travels in the sheet item so it is available on first opening. The preview uses
the selected weight and multiplies the font’s point size by the line spacing, as the reader does. An unchanged draft leaves other
windows’ preferences intact. If the preview loads a previously unavailable font, the reader uses it on
dismissal when it still matches the shared preference.

## The reader on Apple systems

Measured on an iPhone 14 Pro with the largest book, 4.8 million characters, on 27 December 2026. Before, all text before a
place was laid out; now only the text around it is:

| | Before | Now | Memory before | Memory now |
|---|---:|---:|---:|---:|
| Open at the start | 0.4 s | 0.4 s | 96 MB | 96 MB |
| Open at 99% | 1.8 s | 0.48 s | 425 MB | 106 MB |
| Of it the main thread stands still | 1.4 s | 0.12 s | | |
| Another font size at 99% | 1.9 s | 0.52 s | 448 MB at most | 123 MB at most |
| After it is closed | | | 75 to 142 MB | 54 to 58 MB |

Scrolled up from 99% by a program: at 15 and at 120 points a frame the text never jumped, and 3 of 500 frames took longer
than 16 ms (29 ms at most). At 700 points a frame, several screens in a tenth of a second, it moved by at most 14 points too
much in 6 of 150 frames.

One text view with TextKit 2, as in koro-swift. On the Mac it holds the whole book, on iOS a window of it. New here:

- The text with its styles is made away from the main thread, with the attributes of each kind of block made once. The
  largest book is there after 0.35 to 0.39 s in the simulator.
- Images are shown, and read only when they come on the screen. A bullet, an image and the mark of a scene break are put
  into the text of the screen, so its offsets differ from those of the core: `ShownText` leads from one to the other.
- **On the Mac only the text around a place is laid out.** The heights of the rest are guesses of TextKit. So a far place is found in
  steps: `relocateViewport`, measure, scroll, and again until nothing moves. In the simulator it takes 0.02 to 0.13 s
  anywhere in the largest book, with 40 to 70 MB for a small test program that shows nothing else.
- **On iOS the view holds a window of the text,** 60,000 UTF-16 units on each side of the place in whole paragraphs, and all
  of it is laid out, so no height in it is a guess. TextKit goes through all paragraphs before the screen for each one
  that comes in at the top while the user scrolls back. With the whole book in the view that made one step in four longer
  than a frame of the iPhone; 7 of the 39 test books are long enough for it. koro-swift had decided against a window
  until measurements ask for one, and had not measured a book of this length.
  - The next window comes when less than 30,000 units are left on a side, a tenth of a second after the text has come to
    rest and with no finger on it; until then it waits. A key or VoiceOver scrolls without a finger: then a third of a
    second after the last step. The line at the reading line stays where it is.
  - A note takes the layout of its words away, and an edit of several places that of all between them. So each note is
    an edit of its own, and what is gone is laid out again at once.
  - The thumb of the scroll bar takes windows of 10,000 units on each side, and the whole one when it is let go.
  - After a change of the width the same window is put into the view again half a second later, not in each step of a
    resize. To lay it out again is not enough: TextKit went on with the paragraphs it had at the old heights, and the text
    was another one, by 17,000 units in a test.
  - `relocateViewport` is only for text that is not laid out. It forgets the heights before the place: the line on the
    screen stayed, but a few steps up was the start of the window. So the tests look at the heights of all paragraphs.
  - A scroll without a finger is reading, as on the Mac. What the system moves with the bars, and what was just put
    somewhere, is not.
  - `State.window` leads from the storage to the text on the screen, `ShownText` from there to the text of the core.
  - Left: a throw of more than 28 screens without a stop ends at the edge of the window, and goes on after it. While
    something is selected the window stays until nothing is, and Select All takes the window and not the book. VoiceOver
    itself is not checked at the edge, only a scroll without a finger.
  - Tried and dropped: to lay out 32,000 units before the place ahead of time, with the whole book in the view. It only
    put the slow frames off, and needed a rule for each way to come to a place.
- The paragraphs on the screen are found from those that are laid out there. `textLayoutFragment(for:)` goes through all
  that were ever laid out, and took half a second after some reading.
- On the iPhone the place is held for a second, since the animation of a rotation moves the text after its layout.
- On the Mac AppKit does not move the view along when text above the screen proves higher than guessed by more than a
  screen. The text jumped by up to 2400 points while it was scrolled up. The text view corrects that in its own layout.
- **The scroll bar is ours** and goes by characters: that of the system goes by the guessed height, and jumps.

Measured on the iPhone 14 Pro in a separate text view with the paragraphs of the largest book, from 99% of it, 60 points a
step. A frame there is 8.3 ms:

| | The whole book | The window |
|---|---:|---:|
| Steps back over 8.3 ms | 170 of 700 | 0 of 1420 |
| The longest | 48 ms | 1.6 ms |
| Steps on which the text jumped | 0 | 0 |
| To open there | 127 ms | 35 ms |
| The next window, at rest | | 72 to 95 ms |

In a recording of the simulator, 30 new windows under a still text changed no frame. With 30,000 units on each side a new
window took 60 ms.

In the app, in the simulator, thrown back with a finger from chapter 381: about 101 screens with three new windows, no layout
pass over 5.2 ms. A new window took 77 to 107 ms and moved the line by 0.15 points at most. After the scroll bar and after
another font size, 22 screens each: none over 0.4 ms. A step of the thumb took 5 to 6 ms. Tried by hand on the iPhone on
28 December 2026.

**An item of the contents opens where it leads:** the section it names, else the start of its chapter. koro-swift opened the
start in both cases. Its rule was about old places: a book has one current place, so a chapter that was left halfway is
opened from its beginning and not from there (decided 21 December 2026). An anchor is no old place, but the one the user
chose (made clear 27 December 2026).

**A link inside a text is no reading.** The place is saved only once the user reads on, and a button leads back.

**Another width breaks the lines elsewhere,** so the words at the reading line are brought back to it, after a turn of the
phone or once the window has its new size.

**The notes of a book are shown together,** under its chapters, from any place in it. koro-swift showed those of the current
chapter alone. A note is still kept with its chapter, which its place is in.

What belongs to playback (the spoken word, following it, its keys) comes with phase 3.

### Links, VoiceOver and the keyboard

A link and a note reference have the `.link` attribute, so the system finds them by itself: the text view of the iPhone gives
VoiceOver its paragraphs and links as elements, with a rotor for the links, and that of the Mac gives the links as elements that
can be pressed. No tree of our own is needed for that. On the Mac the system has no key for the links of a text: there Tab goes
through those on the screen, and Return follows one. Copied text has no links, as our addresses say nothing to other apps.

The text view of the iPhone compares the whole text with its copy each time it is asked for one of its elements. Measured in the
app, in a simulator on the Mac, on 27 December 2026:

| Book | Characters | Elements | The first time | Each time after it |
|---|---:|---:|---:|---:|
| Bloodlands | 1.3 million | 8,154 | 0.13 s | 9 to 13 ms |
| The largest | 4.8 million | 21,380 | 0.21 s | 31 to 47 ms |

The tests of the interface ask for the elements one by one, so with a book they take minutes. This says little about VoiceOver:
how often it asks for each step has to be measured on an iPhone while someone uses it. Only if that is slow is there something to
do, first of all to keep the list of the system until the text changes.

## Rules learned here

- **One library for each folder.** Opening removes files that nothing names, and an import writes its files before the store
  names them, so a second `Library` would take them away. It gets `InUse`, in the same process and in another one. On iOS
  only the process itself is watched: the system can end an app that holds a file lock while it is suspended.
- **The app is called only on the stack of its own thread.** Android compares the stack with that of the thread. An import
  that called from a larger stack was cancelled or not as the addresses fell. The deep part has a thread of its own now.
- **A file that is given to the library stays where it was until the change is stored.** It can be the only copy.
- **No number without a value is stored.** JSON writes NaN as nothing, and the record could not be read again.
- **What a screen shows is read whole,** in one call and at one moment (`screens.rs`): an open text with its place and images,
  the page of a book, the notes under their chapters. Read piece by piece, a sync could come in between and give the place of
  one text and the words of another. The notes in the text are read apart from it, so each names the text its range is in.
- **What belongs to a book is said by the core:** whether an entry opens in its book (`Entry.reads_in_book`), the rows of the
  contents, the chapter to resume, and which links the system may open. Both apps had rules of their own for it.
- **What changes nothing raises no version** and tells nobody: it would win over a real change of another device, or bring
  back what was deleted there. An edit is compared with what the user started from, which says what they changed, and with
  what is stored, since another window can have made the same change.
- **A place saved again keeps its date,** but only while it is newer than the seconds. Listening gives both the same date;
  the same place chosen after it is where the audio starts. The place of the book follows all the same.
- **What is being written is not lost to a deletion.** On Apple a screen whose text or folder was deleted elsewhere stays while
  its editor has changes (`WindowModel.isWriting`). Saving then offers to copy the text, and to make a new entry of it when
  the folder is still there.
- **An editor says what it started from.** If the text is another one by now, the core refuses, and the user chooses. The
  properties of a folder are changed one by one.
- **A failed read is no missing record.** A screen closes only when the core says that something was deleted. After any
  other failure it shows why and keeps what it had.
- **The store notes what a change touched** (`notices.rs`), with triggers that compare the columns. No command says it, so
  none can forget it: not a merge, and not a deletion that the store carries on to the entries of a folder. What is stored as
  it was is told to nobody.
- **A change takes the time once,** from the clock of its library. A test sets it, for each of its devices.
- **A saved place is not a change of everything.** It comes all the time, so a reader asks again only for notes and
  entries that changed.
- **What was asked for last is shown.** A text takes a moment to be made; one that is overtaken by an edit, another style
  or another choice is dropped, and so is its error. The Apple reader makes one text at a time.
- **A read of a cancelled task is dropped, a change is not.** The core does not notice that a Swift task was cancelled. So
  `LibraryModel.ask` only reads, and drops what comes too late; imports and changes go other ways and always tell how they
  ended.
- **A message belongs to a window.** What fails is said in the window it was asked for in; what no window asked for, or whose
  window is closed, in the one the user turned to last (`LibraryModel.show`).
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
| An edit clears the place of the user | The place moves with the words around it, and keeps its date | The user stays where they were, and new audio starts there |
| Continuous playback raises the version of its folder | It has only its date | The switch would win over a name given on another device |
| Saving what did not change raises the version | It is no change | As above |
| `observedVersion` keeps the version of a deletion that waits for a screen (`ItemsInUse`) | No such field, and no deletion waits | The screens show copies, so nothing breaks when a record goes. The one other use, a folder that stays for an entry moved into it, takes its new version from the deletion in the same merge |
| A quote is found by canonical equivalence | Unit by unit | The quote is cut from the same text |
| The caller says what a note quotes | The library cuts it from the text | It cannot differ from its range |
| The user switches between a grid and a list (Apple) | No switch: folders and books are always covers, entries always a list | A cover says what a book is, and an entry has none |

The rules for a sync are kept from the start: versions, dates of their own, tombstones with the folder something went with.

The source of a text keeps its directives (`{skip}`, `{ignore}`, `{unspoken}`): a recording can come long after the text.
They are taken out only where the text is shown. A mistake in them loses nothing: the header is then shown as it is
written, and phase 4 has to say what is wrong with it before it aligns.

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
| The text of the whole book | 35 ms | 0.13 s | 0.15 s |

- The figures for the Redmi are those of the core, run from a shell. The import in the app was measured before the change
  below, and includes the copy of the file and the cover.
- **More threads made it slower.** The book took 0.8 s on the eight cores of the Redmi and takes 0.13 s on one thread:
  they waited for each other's memory. A document was also parsed twice.
- In the emulator the app takes 83 MB with the book open. Of 238 frames of fast scrolling 5 were late.

## The reader on Android

A list of paragraphs, laid out only where they are seen, so a jump to any place is exact and no height is guessed. The
thumb at the edge moves through the text, not through pixels. Compose keeps a selection only of what is on the screen,
so the reader has its own: a range of the whole text, of which each paragraph draws its part.

The screens follow those of Apple: a book opens on its own screen, a link is no reading and has a way back, a chapter
outside the flow opens on its own. A link answers a tap up to 16 points beside it, since the number of a note is narrower
than a finger. A screen reader gets the links of a paragraph as its actions, each with a name of its own, or one action
that lists them when there are more than eight: from 32 on Compose stops the app. A chapter with nothing in it opens where
the next one begins.

**The notes** open in a sheet over the reader: those of the whole book, also in a chapter that is read on its own. The place
of a chosen note is saved itself, since the end of a text does not come up to the reading line. A comment that is being
written outlives a turn of the phone and the deletion of its note; Android ends an app that wants to keep a megabyte for its
screens, so a long one is kept in memory only. In the text a note is underlined by its letters: the path of a selection goes
on to the edge of a line that is broken at a dash.

**A text that cannot be read** says why and can be tried again. The reader closes by itself only when the core says that the
text was deleted.

**Backup:** the cloud of Android gets nothing (`data_extraction_rules.xml`), as it takes 25 MB at most. A move to a new phone
takes the whole library along.

**A place is taken while the text is on the screen.** Once a screen is gone nothing says where its lines were, and the
start of the paragraph was saved in place of the line. The place found last is saved now.

`LibraryModel` holds the library for the process and says what changed, `BookImporter` imports, and `ReaderModel` keeps the
place and follows links. None of them knows a screen, so they are tested on the Mac with a core that is not there.
`scripts/test-android.sh` runs those tests, and with `emulator` those of the reader with the real core. The latter have an
app of their own, since a device test uninstalls its app with all its books.

A line is found by the last measuring of the list alone. The coordinates of what is on the screen come a frame later, and to
wait for frames was a guess.
