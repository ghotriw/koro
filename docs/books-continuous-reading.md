# Continuous reading of a book

Status: **built** (2026-12-19): steps 1–4 are committed (817293e, df42a29, cadb7bb, f70cb54), step 7 in
1b9d425, a6c35e8, 0a08a91 and 832271e; see
[Progress](#progress). Part of [the book support plan](books-plan.md), Phase 3, after
[books-library.md](books-library.md) step 4. The measurements behind it were made on the throwaway branch
`spike/whole-book-reader` (commit 1e9b69c, not merged).

A book reads as one scroll: the end of a chapter is followed by the start of the next one, as in a printed book.
Storage, generation, sync, alignment and notes stay per chapter, as today. The book has one reading place, a chapter
and an offset in it (decision 7, revised 2026-12-19; built in step 7).

## Measurements

macOS and an iPhone 14 Pro, both Debug builds; the iPhone display ran at 60 Hz, so frame times there say nothing
about the 8.3 ms budget at 120 Hz. Real EPUBs of 67–82k words and synthetic text of 30k–300k words. One to three
runs per point: enough for typical costs, not for the rate of rare failures. Times run from the change until the
main run loop next goes to sleep (a `CFRunLoopObserver` at `beforeWaiting`): an indirect estimate that includes all
main-thread work of that turn, not one operation's CPU time, and does not confirm that a frame reached the display.

| | Mac | iPhone |
|---|---|---|
| Open (first frame) | real books 67–82k: 150–190 ms | synthetic 100k: 116 ms; 300k: 189 ms |
| Font size change | real books: 145–210 ms | synthetic 100k: 83 ms; 300k: 152 ms |
| Far jump to 88 %, exact | real book 82k: 147–149 ms | real book 82k: 164–205 ms; synthetic 300k: 515 ms |
| Footprint after open / peak while scrolling | real book 82k: 58 MB / —; synthetic 300k: 88 / 161 MB | synthetic 100k: 35 / 121 MB; 300k: 64 / 91 MB |
| Following the spoken word at 88 %, prefix layout (today) | real book: 12 ms median, 126 ms after fast scrolling | real book: 25 ms median, max 188; synthetic 300k: max 409 |
| Same, layout by reason (step 1) | real book: 6 ms median, max 12 | real book: 13 ms median, max 17 |

Confirmed:

- The cost of opening is our own preparation of the attributed string (`MarkdownTextHelper.attributedString` and
  `DisplayMap.decorate`), linear, about 0.6 ms per 1000 UTF-16 units on the Mac. `setAttributedString` takes about
  1 ms: TextKit 2 lays out lazily.
- Scripted scrolling through the whole book: no frame over 33 ms, at most one hitch per run.
- The estimated document height swings by hundreds of thousands of points on real books, so the system scroll
  indicator is unreliable. A full layout does not keep it stable.
- Standing still and scrolling slowly, the text under the reading line stays put, in our reader and in a bare text
  view.
- A single far jump or restore lands exactly only when the text before it is laid out (`ensureLayoutThrough`, added
  in 7b00d3c): exact in all runs with it, wrong by 46k–441k points without it or with `relocateViewport(to:)`.
- The prefix layout on every followed word causes the following spikes; laying out only the word when it is near
  the viewport removes them and keeps single jumps exact.

Open (answered by the device check, step 5):

- **Text moving on fast scrolling.** Scripted fast scrolling deep in the book (88 %) moved the text once or twice
  per run by about 185k points on the Mac, and intermittently on the iPhone; a bare `NSTextView`/`UITextView` with
  the same string does the same. Whether a person sees it with a finger is not known.
- **Accuracy of jump series.** Series of 50 random jumps missed by more than a line in 4 of 36 jumps on the Mac and
  7–17 of 36 on the iPhone (19–47 %); all Mac misses were backward jumps from deep in the book. The harness compared
  against a reference layout taken once before the series, which may have gone stale, and its restore row was
  broken, so the numbers may be wrong either way. Until checked, positioning after repeated jumps is not confirmed.
  Neither `settleReveal` alternative (correction on `textViewportLayoutControllerDidLayout`, none) removed a large
  miss.
- **Books larger than measured** (over about 2,000,000 UTF-16 units) and one huge document in a book.

## Decisions to review

1. **Books only; auxiliary chapters stay out of the flow.** The continuous reader opens for a primary chapter
   (`isPrimary`) of a folder of kind `book` whose chapters are documents. It holds the book's primary chapters in
   reading order (`BookTextBuilder.readingOrder`). Playback follows the same order.
   An auxiliary chapter (`isPrimary == false`, EPUB `linear="no"`) is meant to be reached by a link, not read in
   sequence, so it is never part of the flow (decided 2026-12-19, superseding an earlier draft that put it there):
   - a note reference into it opens the note in the read-only sheet, as today (`NoteReferenceText`);
   - choosing it in the contents or the chapter list opens its whole text in the same kind of read-only sheet;
   - playback skips it, as today, and it is not spoken in this phase.
   Ordinary links into an auxiliary chapter still do nothing; opening them in the sheet is a later step. A Markdown
   entry and every collection open in today's one-entry reader.
2. **One text view holds the whole book, with no size limit.** No window of chapters, no custom
   `NSTextContentManager` and no second book reader for large books: the measurements give no reason for any of
   them, and a limit would only restate where measuring stopped. The real limits of this design are still to be
   found: the largest book available is part of the device check, and a limit or a window comes only from what that
   shows.
3. **The book text exists only in memory.** It is built from the chapters' projections and never stored, synced or
   backed up. No version changes. Every coordinate that leaves the reader is a chapter's own: notes, positions,
   word timings, contents anchors, and the book's reading place, which is a chapter and an offset in it.
4. **Between chapters is a separator** of one paragraph break that belongs to no chapter. A chapter whose document
   cannot be read appears as a short placeholder paragraph ("This chapter cannot be opened"), which belongs to no
   chapter either; the others read normally.
5. **Caching follows the chapter rule.** A book text with every chapter readable is cached for the open book. One
   that holds a placeholder is never cached, as the empty projection of an unreadable chapter is not
   (`Entry.projection`): a document that arrives or is repaired with the same hash shows on the next build.
6. **The current chapter** gives the title, the menu (player settings, regenerate, realign, share), the notes sheet,
   the bottom bar, and the chapter passed to `session.noteReading`. It is set by the last of these events:
   - The user chose a chapter or a place in it (the book screen, Resume, contents, the chapter list or a note):
     that chapter is current, even when it is too short to reach the reading line or
     sits at the end of the book. A dedication of two lines opened from the contents is current, so its audio can
     be generated.
   - The reader starts following playback (decision 8), or follows it into another chapter: the chapter of the
     spoken word is current. Open chapter 3 from the contents, press Play, and when playback moves on to chapter 4,
     chapter 4 is current.
   - A manual scroll stops: the chapter at the reading line is current.

   The text view reports two events for this: the shown place after every move, whatever caused it (current
   chapter), and the place the user scrolled to (reading place, decision 7). Today only the second exists.
7. **The book has one reading place** (revised 2026-12-19; the rules are in
   ["A book's reading place"](books-plan.md#a-books-reading-place)). It is a chapter and an offset in that chapter,
   saved when the user reads or names a place, in any chapter, with or without audio; never when the reader only
   shows one. The earlier rule, a place per chapter and only for chapters without audio, lost the place read past a
   chapter with audio and opened a chapter from the contents at an old place inside it.

   | Event | Opens at | Saves the reading place |
   |---|---|---|
   | A manual scroll stops | — | yes, the place at the reading line |
   | A contents item, a row of the chapter list | the chapter's start, also when the item names an anchor (decided 2026-12-21) | once the user scrolls or plays (decided 2026-12-23) |
   | A note | the note's start | yes, the note's start |
   | Resume, the book screen, opening after a relaunch | the reading place | no |
   | A font change | the place it shows | no |
   | Following playback | the spoken word | only by the playback rule of the plan |

   While playback intends to play a chapter of this book (`playWhenReady`, waiting included), a manual scroll saves
   nothing: playback has priority. While it is paused or stopped, every row above applies, and the place is the
   chapter's own position too: the paused audio goes there (decision 8), and a text the session does not hold keeps it
   for its next Play. A book that does not play opens following only when the reading place equals the session's audio
   position in text; one that differs opens in free reading. Play after reading on starts at the shown place, from the reader,
   the mini-player and the system controls alike (the plan's table "Which control does what").
8. **Highlighting, scrolling and following are separate.**
   - *Highlight:* the session's word, mapped into the book, whenever the session holds a chapter of this book. It
     never moves the view by itself.
   - *Where to scroll*, in this order: an explicit navigation by the user (a note or contents);
     the place the reader opens at; the spoken word, only while the reader follows playback.
   - *Following* (revised 2026-12-22): while the book plays the audio leads the text, and while it is paused the text
     leads the audio.

     | The book | Behaviour |
     |---|---|
     | Plays, or waits to play | The view keeps the spoken word in sight, across chapter boundaries. The user can scroll anywhere, also to other chapters; three seconds after the last touch the view goes back to the word, and its chapter is current again. A note or a contents item opened meanwhile shows for the same three seconds. |
     | Paused, nothing read since | Play continues at the exact seconds of the pause. |
     | Paused, the user scrolled or chose a place | The session goes there, to another chapter too: the highlight, the progress bar, the mini-player, the Lock Screen, Previous, Next and Play all have that one position. The text itself does not move. |

     A manual scroll moves the session once the text has been still for 400 ms (`PlaybackSession.readOn`), so chapters
     that are scrolled past load nothing; a named place moves it at once (`choosePlace`). Play, a skip, Previous, Next,
     leaving the reader and leaving the app take a waiting place immediately. Another scroll, the progress bar and a tap
     on a word drop it: a time on the progress bar or the Lock Screen belongs to the audio that is loaded, not to the
     chapter just scrolled to. On the word the audio is at, the exact seconds stay; no history of pauses is kept. The move loads
     the audio paused and never starts speech.

     Every audio file has timings of its text ([why](books-playback.md#audio-always-has-timings)), so every place has its
     second, whether the audio was generated, spoken on the fly or chosen as a file.

     Reading another book or article never touches the session, playing or paused: it saves the place there, where its
     own Play starts. Reading without having played anything makes no mini-player. A newer place from another device
     moves a paused session and the text, which goes to the place itself where no word marks it; the end of a chapter does not.

     The return needs no further word, so it also comes after a pause pressed meanwhile, unless the user scrolls again
     once paused.
     It is one task, started again by every touch. A finger on the text or a selection holds the view with nothing
     waiting, and the three seconds start when it ends. A word more than two screens away is a jump, not an animation.
     Moving the paused audio with a skip, the progress bar, Previous or Next takes the text and the reading place
     there. Following across a chapter boundary takes the session's change of chapter directly, not the shown place;
     following into a chapter that waits for audio scrolls to its start.

   - *Choosing a place never moves playing audio*: a note or a contents item leaves the session's position as it is.
     Listening from there is a tap on a word, or a pause first: a place chosen
     while paused is where Play starts.

   - *Articles* follow the same rule in the one-entry reader. The only difference is that a book links its chapters on
     one screen, so reading on can lead to another chapter; in an article the place is always in that article.

   - *Controls.* Inside the book there is no mini-player and no "Back to playback" button. The player bar controls
     the session's chapter while the audio leads, wherever the user has scrolled, and the current chapter while the
     text leads. Elsewhere, the book screen included, the mini-player shows the session's chapter, which is the
     one Play starts. Its close button is always there: it saves the position and ends the session.
9. **A note stays inside one chapter.** "Add Note" is not offered for a selection that crosses a chapter boundary.
10. **The reveal chooses its layout by reason.** Following a word inside the laid-out viewport lays out only that
    word, and a word after it, up to one viewport length past its end, the text from the viewport's end through the
    word, so the layout stays contiguous and the word's place exact. Every other reveal (opening, restore, note,
    contents, font change, a word before the viewport or far after it) lays out the text before it. No distance
    constant and no shared state: the reason comes from `render`, the viewport from the text view's own layout
    manager. This also helps today's reader in long chapters.
11. **Known limits** in this phase: the system scroll indicator jumps on real books, and a font change rebuilds the
    whole string on the main thread (up to about 200 ms measured). The open questions above are not accepted
    limits: step 5 answers them, and step 6 fixes what it finds.

## Implementation steps

Each step builds on both platforms, keeps the tests green and is committed on its own. There is no setting and no
second way to read a book (decided 2026-12-19): from step 3 on, every primary chapter of a book opens in the
continuous reader, and an auxiliary one in the read-only sheet of decision 1. Until step 4 is done, a chapter with
audio shows no player bar there; that intermediate state is accepted, as Koro has no users besides its developer.

### 1. Reveal by reason, and its accuracy

- `RevealReason` (`jump`, `follow`) chosen in `TranscriptTextView.render`: `follow` when only the active word moved
  and nothing was rebuilt, opened or navigated; `jump` otherwise. The coordinator carries it to `scrollToRange` (iOS)
  and `reveal` (macOS).
- `ensureLayoutThrough(_:reason:)`: for `follow` with the word inside
  `textViewportLayoutController.viewportRange`, the word's range; with the word after it, up to one viewport length
  past its end, the text from the viewport's end through the word; otherwise the prefix, as today. Laying out only
  the word outside the viewport would leave the text between them estimated and place the word wrongly.
- `settleReveal` stays as it is: no measurement favoured an alternative.
- Tests: the choice as a pure function of reason, word offset and viewport range. On a device, in today's reader:
  following through a long chapter; a note and a contents jump deep in a chapter with line spacing 2.0, backward and
  forward, several in a row; restoring a place on opening. A miss is checked by the word at the reading line, not by
  geometry.

### 2. Book text and its map

- `BookText` (nonisolated, `Sendable`, in `Koro/Books/`): built from the primary chapters in reading order, each
  given as its entry ID, text identity, projection, image placements and block styles, or as unreadable. It holds
  one `TextProjection` of the whole book, made with the public initializer from the shifted blocks and inlines
  (anchors are left out: they are resolved in the chapter), the shifted image placements and block styles, and the
  map.
- `BookTextMap`: the pieces with their start offsets. Book offset → (chapter, local offset) by binary search, and
  back; a range → the chapter range it lies in, or nil when it crosses a boundary or lies in a separator or
  placeholder; the chapter at an offset (a separator belongs to the chapter after it).
- Building: the chapters' documents are read on the main actor, decoded and projected off it, without filling the
  chapter document and projection caches, whose bounds stay as they are. Cached by decision 5, keyed by folder ID,
  projection version and the ordered pairs of entry ID and `documentHash`, one book at a time.
- Tests: round trips at every boundary (start, end, the separator, empty and image-only chapters, an unreadable one,
  the first and last chapter); surrogate pairs and combining characters at a chapter's start and end; a range across
  a boundary; shifted images and block styles; the book text equals the concatenation of the chapters' texts and
  separators; the key changes when a chapter's document or the order changes; a book text with a placeholder is not
  cached and the next build after the document arrives has none.

### 3. The continuous reader, reading only

- `BookReaderView`: one `TranscriptTextView` on the book text, the chrome of the current chapter around it, no
  `.id(entry)` rebuild when the current chapter changes. `ReaderView` decides which reader opens, by decision 1.
- `TranscriptTextView` separates what it highlights, where it scrolls and whether it follows (decision 8): the
  scroll target comes from the caller's navigation, the opening place or, while following, the word, never from the
  highlight. It reports the shown place after every move and the user's reading place separately (decision 6).
  Today's reader passes the same values it uses now and behaves as before.
- `TranscriptTextView` takes a ready `DisplayMap`: the book passes `BookText.displayMap`, built by each chapter's
  rules and shifted, never one rebuilt from the book's shifted `imagePlacements`, which would put an image at the
  start of any chapter but the first against the text before it without a line break.
- A chapter of only images has no text in the book (its images are display-only), so no offset belongs to it: a
  manual scroll never makes it current, and while its image is on screen the title shows a neighbouring chapter. It
  is current when the user chooses it (decision 6). Known behaviour, not a defect: such a chapter has nothing to
  speak.
- Opening at a chapter: its `startRange` (a note or a contents anchor) or its reading place, else its start, mapped
  to the book; that chapter is current by decision 6.
- Notes of every chapter of the book, mapped to the book for underlining; the notes sheet shows the current
  chapter's. "Add Note" by decision 9. A tap on a note reference resolves in its chapter.
- Previous and Next move playback and the reader follows. They remain available while the session waits for
  audio if the displayed chapter is the session's chapter and there is a neighbour in that direction. To change
  chapters independently of playback, scroll or use the contents.
- Tests: which reader opens; the current chapter after a choice, a manual scroll, a short chapter opened from the
  contents and the last chapter of the book; every row of the table in decision 7; a note in chapter 3 underlined
  at the right book range. A test book with a dedication and a short poem before chapter 1, so that
  several chapters fit on one screen.

### 4. Playback in the continuous reader

- View models for the current chapter (player bar, Play, skip, the cued position) and for the session's chapter
  (word timings for the highlight), created on demand and kept only while needed. `readerOpened`/`readerClosed`
  follow the current chapter; `prepare` runs only on opening and on Play, not while the user scrolls past chapters.
- The highlight, the scroll target and the following state by decision 8, with the reason of step 1: the "Back to
  playback" button, and the mini-player scrolling this reader when the session holds a chapter of the same book.
- A word tap seeks in its chapter (`session.play(chapter, at:)`) and makes the reader follow; a tap in a chapter
  without audio does nothing, as today.
- The waiting label, the mini-player and the generation and alignment sheets work on the current chapter.
- Tests: the session's word in chapter 10 is highlighted but does not move a reader opened at chapter 3 from the
  contents; a following reader follows after the automatic advance and a free one does not; a manual scroll that
  hides the word makes the reader free and "Back to playback" makes it follow, also while paused, without changing
  the player's state; playing chapter 3 from the contents to its end makes chapter 4 current; the mini-player of a
  chapter of the same book scrolls the reader and pushes no new one; a word tap in chapter 5 plays chapter 5 at that
  word.

### 5. Device check

On an iPhone (120 Hz, Release) and the Mac, with real books of 60–100k words, the largest book available and the
test book of step 3:

- Scroll through the whole book by finger, slowly and fast, deep in the book included; record whether the text
  visibly moves. Open, change the font size, and make series of contents and note jumps backward and forward from
  deep in the book; record each miss by the word at the reading line.
- Listen across two chapter boundaries with the screen on and locked; scroll away and back with "Back to
  playback", also while paused; return through the mini-player from another chapter; open another chapter from the
  contents while playing.
- Short chapters: open the dedication from the contents and generate its audio; open the last chapter.
- Notes in two chapters, a note reference into another chapter, reading places of chapters without audio after
  relaunch, Resume from the book screen.
- After step 7: listen to the middle of a chapter with audio, pause, read on two chapters, relaunch: Resume opens
  the place read, the mini-player still holds the paused chapter, Play in the reader starts at the place read; the
  same place on a second device after sync.
- Decide from this: whether visible text movement or missed jumps need work before turning the reader on; a limit
  or a window for large books; a custom chapter progress instead of the scroll indicator; building the attributed
  string off the main thread.

### 6. Fixes from the device check

- Fix what step 5 requires.
- Update [books-library.md](books-library.md) and [books-plan.md](books-plan.md) with what was built and checked.

### 7. One reading place for the book

Decided 2026-12-19 (decision 7, revised); rules in ["A book's reading place"](books-plan.md#a-books-reading-place).

- Model: the reading place on `Folder` (chapter id, offset, projection version, `renderedTextHash`, one date), in
  the sync manifest and the backup as one value; the newer date wins whole; a place for a missing chapter or
  another text identity is not applied. No version is raised; the developer deletes the store.
- Reader: `ReadingPlaceSaving` saves the book's place by the table of decision 7, with no exception for chapters
  with audio, and nothing while playback intends to play a chapter of this book; it never writes a chapter's
  `textOffset`. `BookOpening` opens at the book's place, and a contents item without an anchor or a chapter-list row
  at the chapter's start, with the plan's fallbacks when the place does not apply. `PlaybackFollowing.opens`
  compares the reading place with the session's audio position, not only the chapter.
- Play: in a freely read reader it starts at the shown place (the seconds of the word there);
  following, in the mini-player and the system controls it continues the session.
- Session: while it intends to play a chapter of a book, its saves also move the book's place (the end of the last primary chapter sets its end).
- Book screen: Resume and progress from the reading place, by the formula of the plan; `lastEntryID` stays for
  collections.
- Remove "Convert to Book" and "Convert to Folder" with `Folder.convert(to:)` and their tests.
- Tests: reading past a chapter with audio saves the place; a contents item without an anchor opens the chapter's
  start after an older place inside it; a scroll while playing or waiting saves nothing and one while paused does;
  pausing at the start of chapter 3, reading to its end and reopening opens at the end in free reading, and Play
  there starts at that place; a manual scroll while paused makes the reader free even with the paused word on
  screen, and Play then starts at the shown place; choosing a short last chapter that never reaches the reading
  line makes it the shown place, and Play plays it, not the chapter before; Play while following continues at the exact seconds; reading never changes a chapter's
  `textOffset`; the end of the last chapter gives 100 %; progress is 0 % at the start; a place whose chapter changed
  text opens that chapter's start; an unreadable chapter keeps the place; a peer's place with another text identity
  is not taken; a place and its chapter never merge apart.

## Progress

**2026-12-19.** Steps 1–4 are built and covered by unit tests (macOS app tests, `SpeechAlignment` package tests,
macOS Debug and Release builds, the iOS IPA build):

- Step 1 (817293e): the reveal lays out by reason; a followed word just after the viewport lays out the text from the
  viewport's end, not the word alone.
- Step 2 (df42a29): `BookText`, `BookTextMap`, `BookTextBuilder` and `BookTextCache` in `Koro/Books/BookText.swift`.
  The separator is `"\n"`, the placeholder "This chapter cannot be opened"; node paths in the book's projection are
  prefixed with the chapter's index; the book passes its own `displayMap`.
- Step 3 (cadb7bb): `BookReaderView` for every primary chapter of a book, with no setting; auxiliary chapters open
  in a read-only sheet (`AuxiliaryChapterView`), and Resume never leads to one. The scroll target is chosen apart
  from the highlight (`ScrollTarget`); the rules of decisions 1, 6, 7 and 9 are pure functions in
  `BookReadingRules.swift`.
- Step 4 (f70cb54): `BookPlayback` keeps a model for the current chapter and one for the session's; every chapter
  the reader visits stays registered with the session until the reader closes, the session's chapter last, so
  scrolling never stops a preview or drops a cue. Following, free reading, "Back to playback", the mini-player
  scrolling the same reader, Previous and Next following the session, and choosing a place never moving the audio,
  by decision 8.

Device check (step 5): the developer used the reader on a device and found nothing wrong. The list of step 5 was
not worked through item by item, and nothing was measured, so the open questions under
[Measurements](#measurements) stay open; problems are expected to show in use and are fixed as they come (step 6).

**2026-12-19, step 7.** The book has one reading place, built as the plan describes it and covered by unit tests
(`BookReadingPlaceTests` and the changed book tests; macOS app tests, `SpeechAlignment` package tests, the iOS IPA
build). Not checked on a device.

- Model: `Folder.readingPlace` (`BookReadingPlace`: chapter, offset, text identity, one date), set by
  `setReadingPlace` (dated after the stored one, the same place again changes nothing, never an auxiliary chapter)
  and taken whole by `mergeReadingPlace` (newer date, a primary chapter here, the same text identity). It is in the
  sync manifest's folder record and in the backup's folder item. The merge needs the chapter's text, so sync and
  restore merge the place after the entries (832271e): sync in a second pass over the folder records, and a place
  whose chapter is still staged waits (`pendingReadingPlaces`) until that entry is applied, then is judged against
  the identity it has; a discarded entry drops its waiting place. No
  version was raised.
- Reader: `ReadingPlaceSaving.saves(_:playbackHoldsBook:)` has no exception for audio and saves nothing while
  `session.intendsToPlay(in:)`; a save writes only the folder, never a chapter's `textOffset`. The reader is
  entered by a `BookEntryPoint`: `resume` (the book's place), `chapterStart` (a contents item, a
  row of the chapter list), `place` (a note) and `session` (the mini-player). It follows only when the
  reading place equals `session.audioTextPlace` (`PlaybackFollowing.opens`); before comparing, a playing session saves
  once so that its place is current. A manual scroll while paused makes the reader free.
- Play: a free reader plays from the shown place (`BookReaderView.shownPlace`, set by the opening place, a named
  place and the place at the reading line after a scroll): the seconds of the word there,
  else the session's own seconds when it holds the chapter, else the chapter's start
  (`PlaybackViewModel.play(fromTextOffset:)`). A following reader, the mini-player and the system controls
  continue the session.
- Session: while it intends to play a chapter of a book, saves move the book's place at the audio position in text;
  entering a chapter sets the audio's place; the end of the last
  primary chapter sets the end. The pause is the last save that moves it. A book no longer records `lastEntryID`.
- Book screen: Resume and progress come from the place (`Folder.placeResolution`: the place, the chapter's start
  when its text changed, the book's start when it is gone); a collection keeps `lastEntryID` and the weighted
  progress.
- "Convert to Book" and "Convert to Folder", `Folder.convert(to:)` and their tests are removed.

Left open: the device checks of the new scenarios in [books-test-scenarios.md](books-test-scenarios.md). An imported
book no longer stays out of sync and backup (step 5 of [books-library.md](books-library.md)): the place travels with it
and is merged once the book is in, in sync (`PendingBook`) and in restore.

## Not in this phase

- A window of chapters or lazy content: only if step 5 shows a need.
- Notes that span chapters.
- Continuous reading of collections or of Markdown entries.
