# Phase 3 design: books in the library

Status: **accepted** (2026-12-18, after two reviews). Part of [the book support plan](books-plan.md),
Phase 3. The data model is accepted in [books-data-model.md](books-data-model.md); this document sets the order of
work and the decisions still needed to build it. Detailed checks are in
[books-test-scenarios.md](books-test-scenarios.md).

Phase 3 turns the `BookImport` package into books in the app: imported, read, played chapter after chapter, synced
and backed up. Speech generation for books stays in Phase 4; Phase 3 plays chapters whose audio was installed by
other means (see [Test book with audio](#test-book-with-audio)).

## Today

- `Packages/BookImport` imports EPUB into `BookDocument` and projects a `ChapterDocument` into `TextProjection`. It is
  not linked to the app target.
- `TextProjection` is built only from a `ChapterDocument`. Markdown entries have no projection: the reader, notes,
  position and speech read `Entry.body` through `MarkdownTextHelper.cleanText`, again on every access
  (`Entry.displayedText`, `ReadingPosition.swift:214`).
- `Entry` has `body`, `bodyHash`, inline `tokens: Data?` and the Phase 1 position and `finishedAt` fields. `Folder`
  has `continuousPlayback`. Nothing else from the plan's data model exists.
- `bodyHash` stands in for the text identity: sync (`SyncEngine.swift:563`) and backup (`BackupManager.swift:342`)
  apply a `textOffset` only when it matches.
- `SyncManifest` hashes every entry's `tokens` on each sync. Lists and the manifest load `tokens` with the row.
- The sync handshake carries only `PeerConnection.protocolVersion` (1). The backup header carries its own `version`.
- `PlaybackSession` always uses the collection policy. `NextEntry.choose` has a tested `book` policy that waits at an
  entry without audio and skips entries with `isPrimary == false`. The session has no `waiting` state.

## Carried over from Phase 1

These Phase 1 items depend on books or were not recorded as checked; Phase 1 is closed with a reference to this list.

- `lastEntryID` and `lastEntryUpdatedAt` on `Folder`: playback updates them, reading updates them only when nothing
  plays ("Reading and listening at once" in the plan). Step 4.
- The `waiting` session state: a book's next chapter has no audio yet, so the session stops there and says so,
  instead of skipping. Step 4.
- The session passes the `book` policy for books: auxiliary chapters are skipped, missing audio waits. Step 4.
- **Open check:** the place survives regeneration from the middle of an entry, on the device that regenerates and on
  a second device that receives the new audio by sync. Part of the device check of step 2, which changes the
  position code anyway.

## Decisions to review

1. **Every entry has a projection.** A Markdown entry projects `MarkdownTextHelper.cleanText(body)` into the same
   `TextProjection` type, with inline ranges of its formatting, before any book reaches the reader. The rest of the
   app reads projections only. This is the riskiest step, so it is done and verified on ordinary entries first.
2. **The Markdown projection lives in the app**, next to `MarkdownTextHelper`. `BookImport` keeps no Markdown code;
   it gains a public initializer of `TextProjection` that takes the text and the block and inline ranges. That
   initializer computes `textHash` itself and validates every range: within the text and on UTF-16 scalar
   boundaries (never inside a surrogate pair). Block ranges follow the block tree, as `TextProjection` already
   builds them: a container spans its descendants, so a range may contain the ranges of its descendants; two ranges
   never overlap partly; sibling text blocks never overlap. An invalid range throws; the caller never supplies a
   hash. Moving `cleanText` into a package can come later and changes no stored data.
3. **Projections are cached in memory** by content kind, scope, `contentHash` and projection version, with a small
   bound (the open chapter, the playing chapter and their neighbours). They are never stored.
4. **One content model per entry.** `EntryContent` (name to settle) is a SwiftData model reached from `Entry` through
   a to-one relationship with a cascade delete. It holds the document's bytes and the word timings. Step 6 measures
   what opening a chapter costs when both are loaded together; if the timings of a long chapter make it slow, they
   split into a model of their own. `body` stays on `Entry` for Markdown entries: no measurement asks to move it.
5. **The book's own data lives in a model of its own.** `BookManifest` holds the contents tree, the resource list
   (book-local ID, media type, hash), the source descriptor and the importer version. Each manifest belongs to
   exactly one folder, through a to-one relationship from `Folder` with a cascade delete; deleting the folder deletes
   the manifest, and the manifest's resource files and source file with it. A manifest is never shared or moved to
   another folder. Small shared metadata (`kind`, `credits`, `language`, `folderDescription`, `lastEntryID`) stays
   on `Folder`. Step 6 checks that the library's folder list loads no manifest.
6. **Resources are files named by their hash**, under the book's directory in Application Support
   (`Books/<folder ID>/`), written once and never changed. Images can be megabytes, and files sync and back up like
   audio. A missing file shows its alternative text. See [Import on disk](#import-on-disk) for crash safety.
7. **The source file is kept** in the book's directory on the importing device and recorded in the source
   descriptor. Not synced; backed up when present; removed with the book.
8. **The store is recreated explicitly, with no migration** (plan decision 9). Step 1 changes `tokens` into a
   relationship and adds the book models, which SwiftData cannot migrate automatically. The first launch of the new
   build says the library will be lost and recreates the store only after the user confirms. To return to the
   previous build, the user needs a backup made **by the previous build, before updating**; the release notes and
   the warning say so. The new build cannot make one of the old store. It never recreates the store on an error. A backup of the
   previous format is refused with a message, as decided; restore is verified only with backups made by the new
   build. To make one recreation likely, step 1 adds every Phase 3 field at once, including the text identity
   fields of step 2. One recreation is a goal, not a guarantee: a later incompatible change repeats the same explicit
   step.
9. **What decides what.** *Revised 2026-12-19:* a book is always an imported document, and there is no conversion
   between folder and book ([the plan](books-plan.md#a-books-reading-place)), so `Folder.kind == .book` goes with an
   imported manifest. The table below and decision 10 describe what step 4 built, to be removed. Three independent
   properties, so a conversion never changes data:

   | Property | Decides |
   |---|---|
   | `Folder.kind` | The screen (book screen or folder list), progress and the next-entry policy |
   | An imported `BookManifest` on the folder | Structural protection and ownership of resources |
   | `Entry` content kind | How the entry is read, and whether its content can be edited |

   A folder with an imported manifest protects its structure whatever its kind: adding, removing, reordering and
   moving single chapters are hidden. Renaming, the cover, `continuousPlayback` and deleting the whole folder stay.
   Document entries are read-only everywhere.
10. **Superseded 2026-12-19: conversion is removed.** Turning a folder into a book and back changed only `Folder.kind`. An ordinary folder turned into a book has no
    manifest: it shows the chapter list instead of contents and stays editable. An imported book turned into a folder
    keeps its manifest, its protection and its read-only chapters; it only shows the folder list and uses the
    collection policy.

## Intermediate builds

Books exist from step 3 and sync and backup carry them from step 5 (built 2026-12-19). The limits that stood between
the two are gone: nothing is left out of a manifest, a merge, a backup or a restore, and the sync screen and the backup
section no longer say that books stay on the device. Format versions are not raised before the release: a step that
changes a format changes it in place, and the developer deletes the store when needed.

## Import on disk

A SwiftData save does not make file writes atomic, so an import works in this order:

1. Write the source file and the resources into `Books/Staging/<folder ID>/`, each resource verified against its hash.
2. Save the folder, its manifest and its entries in one SwiftData save.
3. Rename the staging directory to `Books/<folder ID>/`.

What happens on a failure depends on whether the save succeeded:

| Failure | Action |
|---|---|
| Before a successful save (cancel, import error, failed save) | Remove the staging directory at once |
| After a successful save (the rename fails) | Keep the staging directory; the book's resources are there. Retry the rename at the next launch |

At launch, only after the store has opened, each staging directory is resolved: if the store has a folder with its
ID, the rename is finished; otherwise the directory is an import that never committed and is removed. If the book's own
directory exists already (a restore gave the book files it lacked), the staged files its manifest names and whose hash
matches join it, and nothing there is replaced; if one cannot be read or moved, staging stays for the next launch. Until the
rename succeeds, the book reads its resources from the staging directory. Nothing outside `Books/Staging/` is ever
removed by this cleanup, and nothing is removed when the store fails to open.

## Test book with audio

Phase 3 must check book playback without Phase 4's generation. A test book in `DebugFixtures/TestBook/` provides it:

- A small EPUB with four chapters: two consecutive chapters that will have audio, one without audio, and one
  auxiliary (`linear="no"`) chapter between them.
- Short audio files for three chapters: the two with audio and the one without (AAC from macOS `say`, made by
  `make.sh` from each chapter's text). **Word timings are not stored.** The debug action builds them when it
  installs the audio, from the chapter's current projection, spread evenly over the audio's duration. Highlighting
  is only approximate, which does not matter: the fixture checks the moves between chapters. In return the timings
  are always current by text identity and audio hash and cannot go stale when the projection version changes.
- A debug-only action that imports the test book and installs audio into the first two chapters through
  `AudioLibrary.install`, so it goes through the same path as generation and sync.
- A second debug-only action that installs the third set into the chapter without audio, to check that a `waiting`
  session starts it.

The fixture lives in `DebugFixtures/TestBook/` at the repository root, outside both targets. Unit tests read it by
path. The app copies it into its bundle in the Debug configuration only, through a build phase that does nothing in
Release, and the debug actions are compiled under `#if DEBUG`. A Release build contains neither.

## Implementation steps

Each step builds, passes tests and keeps the app usable. The last item of each step is what is checked on a device.

### 1. Data model and versions

- Link `BookImport` to the app target (iOS and Mac).
- `Folder`: `kind`, `credits`, `language`, `folderDescription`, `lastEntryID`, `lastEntryUpdatedAt`, the to-one
  `BookManifest` (decision 5).
- `Entry`: explicit content kind (Markdown, document, none), the to-one `EntryContent` (document bytes and word
  timings, moved from `Entry.tokens`), `documentHash`, `sourceRefs`, `renderedTextLength`, `isPrimary`, `tokensHash`,
  and the text identity fields used in step 2: the entry's projection version and `renderedTextHash`, the identity
  recorded with `textOffset` and with word timings.
- `Note`: the text identity it was created or last re-anchored in.
- Every reader of `Entry.tokens` goes through the content model; `SyncManifest` uses `tokensHash` and never touches
  the content model.
- The sync handshake declares the protocol, document schema and projection versions; the backup header declares the
  backup format, document schema and projection versions. Any mismatch refuses the whole sync or restore with a
  message that names the format. Raise the protocol and backup versions.
- The explicit store recreation of decision 8.
- Sync and backup of the new scalar fields and of word timings in their new place. Documents and resources are not
  exchanged yet: no document entries exist.
- No other visible change. Check on two devices: after the recreation, create entries, generate and align audio,
  make a backup, restore it into an empty store; sync between two devices; a peer and a backup of the previous build
  are refused with a message.

**Progress (2026-12-18).** Built and covered by unit tests (macOS test run, `BookImport` and `SpeechAlignment`
package tests, macOS and iOS Simulator builds); nothing is checked on a device. What was done and chosen:

- `BookImport` is linked to the app target. `FormatVersions` holds the versions: sync protocol 2 and backup
  format 2 (both raised), the document schema and projection versions read from `BookImport`, and the store format 1.
- Models: `Folder` (`kind`, `credits`, `language`, `folderDescription`, `lastEntryID`/`lastEntryUpdatedAt`, the cascading
  to-one `bookManifest`), `Entry` (`contentKind`, `content`, `documentHash`, `sourceRefs`, `renderedTextLength`,
  `isPrimary`, `tokensHash` and the identity fields), `Note` (identity), `EntryContent` (document and word timings),
  `BookManifest`. **Choices not in the documents, to confirm:** the content model is named `EntryContent`; the
  manifest stores the contents tree and the resource list as JSON `Data` (`BookContentsItem`, `BookResourceRef`), so
  the store schema does not follow every change of their shape; `Entry.tokens` stays as a computed property over
  `content` that keeps `tokensHash` in step, so every reader goes through the content model; the identity fields
  are flat optional fields (`projectionVersion` and `renderedTextHash` on the entry and the note; `textOffset…` and
  `tokens…` pairs on the entry).
- Sync: `SyncManifest` reports `tokensHash` and never touches `EntryContent` except when it sends the timings. The
  hello declares the three versions; a mismatch (or a missing version) refuses the peer before anything is applied,
  and the sync screen names the format. A refused listener answers with a hello that carries no library, so the
  dialer can name the format too. A peer on the old protocol is dropped at the frame, and a build with protocol 2
  names `sync protocol` in the message; the old build cannot say anything.
- Backup: the header carries the three versions and `restoreBackup` checks them before reading any file. The new
  scalar fields and the timings (now in `EntryContent`) are written and restored. Documents, resources, `sourceRefs`
  and `BookManifest` are not exchanged yet.
- Store: `LibraryStore` decides at launch from a format record next to the store (`koro-store-format`). A store
  without the current record is kept and the app asks; only the confirmed button deletes the store files and opens an
  empty one. A store that fails to open shows its error and deletes nothing.

Review fixes (2026-12-18):

- Each text identity now travels with the value it describes. The identity of `textOffset` is part of
  `ReadingPosition`, taken, kept and cleared with the offset (sync, backup and local changes); the identity of the
  word timings is set only where the timings are set (`Entry.setTimings` in sync and restore; the plain `tokens`
  setter clears it when the timings change, and keeps it when the same bytes are set again). The record-version
  path no longer copies either, so a rename or a restore without timings cannot swap an identity under a value
  that stayed.
- `LibraryStore` records the format before it creates a new store. A store without a record is opened, not
  recreated, when a read-only look at the file finds the tables of the current format (`BookManifest`,
  `EntryContent`); one that lacks them or cannot be read still asks first. Nothing is deleted without
  confirmation. The table check is valid for format 1; a later format needs its own distinguishing table.
- A refused connection is marked before it is closed, so closing it is not a failed attempt that dials another
  address, and the peer is not dialed again until sync is restarted.

Second review fixes (2026-12-18):

- A note re-anchored to a new range takes the entry's current text identity, or none when the entry's is not known
  yet; a note whose range stays keeps the identity it was made in.
- The format record is checked against the store file also when it matches: a store without the tables of the
  format (an older build migrated it to its own schema) asks before recreating, as one without a record. An
  unreadable file with a record is opened, so its error is shown. The "could not be opened" screen offers the same
  confirmed recreation.
- The confirmed recreation also deletes the library's files: audio files in Documents, `Covers/` and
  `Application Support/Books/`. Models (`Application Support/Koro/Models`), settings and other files stay. The
  warning says so. It runs only after the confirmation and never on an error. Tests of recreation use temporary
  directories only: a first draft of the old store test would have called it on the real Documents.
- Refusals are kept per peer. A compatible peer connecting removes only its own, and starting or stopping sync
  clears them all.

Silent peers (2026-12-18). An old build drops a frame of a protocol version it does not know without a word, so
the new build saw only a close before any hello. An outbound connection that sent its hello and then closed, failed
or timed out (`helloTimeout`) before the peer's hello arrived now counts as a refusal of that peer: the sync screen
says `<device> did not answer. It may run a different version of Koro; update the app on both devices.` (no version
is claimed, it is not known), the sync log says the peer closed before answering, and the peer is not dialed again
until sync is restarted. A failure before our hello was sent (no connection, a Local Network prompt) retries another
address as before; a close after the peer's hello is an ordinary lost connection. The decision is
`PeerConnection.endOutcome`, applied by `P2PManager.connectionEnded`.

Seen on devices before this change: a Mac on the new build (protocol 2) and an iPhone on the old one (protocol 1)
do not connect, the Mac showed only the search, and no data was touched on either. After this change the same pair
shows the message above on the Mac's sync screen (checked 2026-12-18).

Not verified, and left for later steps or for a device:

- Checked on devices (2026-12-18): the store recreation on the Mac's real library from the previous build; the
  refusal of an iPhone on the previous build, with the message on the Mac; the refusal of a backup of the previous
  build ("The backup format differs: this backup uses version 1, this version of Koro uses version 2. Nothing was
  changed."); a backup made by the new build and its restore; sync between a Mac and an iPhone on the new build.
- The identity fields are only stored, synced and backed up; nothing sets or compares them until step 2, which
  also replaces the `bodyHash` comparison of positions. Offsets and timings computed locally have an unknown
  (nil) identity until then.
- The refusal paths of a live connection (the one-second close, no redial) are not exercised by a test: they need
  a network connection. Only the manager's bookkeeping is tested.
- The store recreation screen was not looked at in a running app.

### 2. Projection for every entry

- The Markdown projection (decision 2) and the projection cache (decision 3). Tests: the Markdown projection's text
  equals `cleanText` on the existing reader fixtures, including Unicode and Markdown regression cases.
- Set the entry's text identity wherever `bodyHash` is set today, and record it with `textOffset`, with each `Note`
  and with word timings (next to their `audioHash`).
- Move onto the projection: `ReaderView` and `TranscriptTextView` (the attributed string equals the projection),
  `NoteAnchoring`, `ReadingPosition` (`displayedText` goes away), `PlaybackSession`, `AudioLibrary`, `TTSService`
  speech input and alignment in `BookCreation`.
- Replace `bodyHash` comparisons for positions in sync and backup with the text identity. Word timings whose text or
  audio identity does not match count as absent.
- Text position while reading: the reader saves `textOffset` at the visible place when the user reads without
  playing, and restores it on opening an entry without audio.
- Check on an iPhone and on Mac: seeking and word highlighting, notes, positions after a kill, alignment, sync of a
  position and a note between two devices, and the open check from Phase 1: regenerate an entry from the middle and
  keep the place here, then on a second device after sync.

**Progress (2026-12-18).** Built and covered by unit tests (macOS test run, `BookImport` and `SpeechAlignment`
package tests, macOS and iOS Simulator builds); nothing is checked on a device.

**Audio identity of timings (decided after review):**
- `Entry.tokensAudioHash` sits next to `tokensProjectionVersion` and `tokensTextHash`. It holds the hash of the audio the
  timings were made for. Timings are current only when the text identity **and** this hash match the entry's
  (`timingsAreCurrent`); a missing hash is unknown, and unknown is stale.
- It is written with the timings: `AudioLibrary.install` names timings it is given for the audio it installs (so
  generation, alignment and the archive import name the exact file); sync and restore take the peer's and the
  backup's value with the timings; `setTimings(_:for:)` (text edits that remap timings of kept audio) names the
  entry's audio. Timings kept while other audio is installed stay named for the old audio and are stale, which closes
  the case of new audio arriving with old timings.
- Audio that is not hashed yet: the hash is `Entry.pendingTimingsAudio`, a value that equals no real hash, so the
  timings are stale meanwhile. `FileHashing.backfillHashes` replaces it with the hash it computes, only when the
  audio's revision is unchanged since hashing began (the existing guard), so it never names timings for other audio.
  A pending mark is never sent: the manifest and the backup write nil for it. A peer's nil is unknown, so the
  timings are stale there until the sender has the hash; when it has, the same bytes arrive under the full identity
  and the receiver adopts it without a transfer (`adoptTimingsIdentity`: only when the peer knows all three parts).
- Format versions: the sync protocol is now 3 and the backup format 3. A peer or backup of version 2 would apply or
  produce timings without the audio hash, which this build reads as stale; refusing it with the message is better
  than silently losing highlighting.
- Store format is 2: the existing store is recreated through the confirmation screen. No identity of old timings or
  notes is filled in.

Decided after review:

- Reading without audio stays limited to entries without audio. Later, an explicit action "Continue playback from
  here" can start playback at the visible place of an entry that has audio; scrolling alone never moves that position.
- A note verified at its quote takes the entry's text identity (see above).
- Re-anchoring uses no surrounding text yet. Protection instead of a guess: if the quote is not at its old place
  and occurs more than once in the new text, the note stays unresolved with its quote and comment; a single
  occurrence is bound wherever it moved. When the edit that made the text is known (`Entry.lastTextEdit`: common
  prefix and suffix of the old and new text, not stored) and the note was made in the text before it, the old range
  is carried across the edit and the quote must be there, so an insertion before a note with a common quote such
  as "the" keeps its anchor; a range the edit touched falls back to the single-occurrence rule. Choosing among repeats needs a stored prefix and suffix (a new `Note`
  field), deferred with the full algorithm.
- On the Mac the reading place is reported 150 ms after the last wheel event, live scroll or key press, at the
  character nearest to the reveal line (also on a space or an empty line).
- A text edit carrying timings (`carryTimings(toEditedBody:)`) renames them only when they are current; stale ones
  stay as they are. `Entry.textIdentity` of a Markdown entry is always the projection's; the stored fields are what
  sync and backup carry. The session's text cache is keyed by entry and identity.

Not verified on a device: everything in the list under this step's check.

### 3. Import and the chapter reader

- Import an EPUB from the Files picker and by drag on Mac: progress, cancel, clear errors from the import report,
  files as in [Import on disk](#import-on-disk).
- Resources are extracted from the archive while saving, one at a time, and checked against their hash; the
  importer stops holding image bytes in `BookDocument`.
- Temporary chapter and resource IDs become entry IDs and book-local resource IDs in documents, contents and source
  references.
- The reader builds a document chapter from its projection and marks: paragraphs, headings, lists and quotes in the
  current text style (presentation is Phase 5). Images show their alternative text.
- Tapping a note reference opens a read-only sheet with the note, also from another chapter. Ordinary links do
  nothing. A chapter whose document does not decode shows an error; the others open.
- Structural protection (decision 9).
- Until step 4 a book opens as an ordinary folder list.
- Check on an iPhone: import two control books, read chapters with notes, cancel an import halfway, kill the app
  during an import and relaunch. Two results are correct: no book and no staging directory, or the whole book with
  every resource and no staging directory left; sync and back up with a book in the library
  (the book is left out and the screen says so).

**Progress (2026-12-18).** Built and covered by unit tests (macOS app tests, `BookImport` and `SpeechAlignment`
package tests, macOS and iOS Simulator builds); nothing is checked on a device. What was done and chosen:

- **Import** (`Koro/Books/`): the library's `+` is a menu with "Import Book (EPUB)…" (Files picker; dropping an EPUB on
  the library window works on both platforms). `BookImportController` runs one import with progress and cancel, and
  shows its result or its error in a banner; the "Details" sheet lists what the import report says was lost or
  repaired. `BookImportService` follows [Import on disk](#import-on-disk): the file is copied to
  `Books/Staging/<folder ID>/source.epub`, **the importer reads that copy** (so the source descriptor describes what
  the book keeps), the resources are written there one at a time, then one save of the folder, the manifest and the
  entries, then the rename. A cancellation or an error before the save removes the staging directory. The models are inserted and saved in a
  context of its own on the same container, so a failure drops that context and never rolls back the library's
  main context and the user's unsaved changes in it; a failed rename after the save keeps the directory, the book reads its files from there
  (`BookStorage.file(named:of:)`) and the next launch retries. `BookStorage.resolveStaging` runs only after the store
  has opened (`LibraryLauncher`): a staging directory with a folder of its name is renamed, any other is removed, and
  nothing outside `Staging/` is touched. If asking the store fails, nothing is removed.
- **Resources:** `Resource` carries `path`, the file's place in the archive, instead of `data`; the importer hashes a
  file while it streams and keeps no bytes. The importer returns a `BookArchive` with the import, and
  `BookArchive.write(_:to:)` extracts one resource into a file named by its hash, through a `.partial` file, and
  checks the bytes against the recorded hash (a mismatch removes the file and fails the import). `BookIssue` no longer
  has `resourceHashMismatch`: the check moved to the write. `EPUBImporter.importBook` honors task cancellation between
  chapters and reports progress.
- **IDs:** chapter IDs become entry UUIDs in links, note references, contents targets and source references
  (`ChapterDocument.replacingChapterIDs`; contents in `BookImportService.convert`; source references are stored per
  entry as `Entry.sourceRefs`). Resource IDs are already book-local and unique in the book, so they stay as the
  importer issued them. The cover resource is also saved as the folder's cover image, so the library shows it.
- **Reader:** `Entry.chapterDocument()` checks the bytes against `documentHash` and decodes them, with a small cache
  by hash; the projection reads through it. A chapter that is missing, altered or unreadable (its empty projection is never cached, so it follows a repair) (including another
  schema version) shows "This chapter cannot be opened" with the reason, and the other chapters open. A tap on a note
  reference opens a read-only sheet (the tap first looks for the character under the finger, with a few points of
  tolerance, so labels such as `*` and `†` work; only then it looks for a word and seeks): a detached note of the chapter, or the block another chapter holds at the anchor.
  Other links do nothing. An image shows its alternative text (or the mark "Image" without one) as an italic line at
  the place of its block, no pixels yet. The line is display only: `DisplayMap` inserts it into the displayed text and
  converts every range between the display and the projection, so taps, selection, notes, highlighting and the
  reading place keep counting in the projection's text, which holds no alt text. A selection across an image line
  becomes a note of the projected text only.
  Position, notes and highlighting use the projection and the identity import recorded.
- **Protection:** a folder with an imported manifest hides adding, importing a ZIP, removing, reordering and the edit
  mode; chapters have no edit, copy or delete (`Entry.isReadOnly`, `Folder.protectsStructure`). Renaming, the cover,
  `continuousPlayback` and deleting the whole folder stay. Deleting a book saves the deletion first and only then removes
  `Books/<ID>/`, its staging directory, its chapters' audio and its cover; if the save fails or the app is killed
  before it, the book keeps its files and the library shows the error. Since step 5 it writes tombstones for the book
  and each chapter, as for an ordinary folder.
- Sync and backup left books out in steps 3 and 4 (`BookExclusion`); step 5 removed that.
- **Formats:** no version was raised. Nothing the formats carry changed.
- Not done on purpose (step 4): the book screen, `lastEntryID`, the `book` policy and `waiting`, the test book. The
  book opens as the ordinary folder list.

Known limits:

- Picking an EPUB while another import runs is ignored; there is one import at a time.
- A single resource is hashed twice (while importing and while extracting), by design: the first pass keeps no
  bytes, the second checks what was written.

Not verified on a device: importing two books on an iPhone and on the Mac, reading chapters with notes, cancelling
an import halfway, killing the app during an import and relaunching, sync and backup with a book in the library, and
dragging a file onto the window.

**Reader styles (2026-12-18, done early from Phase 5; not checked on a device).** `Koro/Books/ReaderBlockStyle.swift`
derives, from the chapter document and its projection, one style per heading or paragraph: its UTF-16 range, its role
(heading level) and the containers around it (quote, bullet, numbered item with its label). `MarkdownTextHelper` turns
them into attributes only, so the string still equals the projection's text; a Markdown entry passes no styles and
renders as before. Decisions:

- Headings are bold and larger by level (1.6, 1.4, 1.2, 1.1, then 1.0 times the reader's size) with space around them.
  Emphasis and strong marks inside a block use the block's size and traits.
- A quote is indented and italic; an unordered list is indented. The bullet carries no text in the projection, so no
  marker is drawn. The edges of an outermost quote or list keep some space from the text around it.
- A numbered item reads its label from the projection (`iv. `, `C. `, `5. 1. `): the label hangs, the text after it and
  the item's further blocks line up. The label's width is measured in the reader's font. Nothing is added to the string.
- The projection separates blocks with one line break, so every block gets space after it (0.6 of the reader's
  size, 0.3 between list items) to show paragraphs apart.
- Lines after a hard break keep the block's indent and get no spacing between them, so verse written with line breaks
  stays together.
- Colors are not changed, so the spoken-word highlight and the note underline work as before. Styles are cached by
  document hash, like the projection.
- Not done: verse and code have no block in the document (the importer flattens them to paragraphs), so they look like
  paragraphs; no left bar for quotes and no bullet glyph, which need drawing beyond attributes. Speech does not use the
  structure (Phase 5).

### 4. The book screen and book playback

- Book screen: cover, title, credits, contents tree, "Resume" (`lastEntryID` and its own position), progress weighted
  by `renderedTextLength`, the chapter list as a fallback when contents are missing or unusable. A contents target
  resolves its anchor through the target chapter's projection; a missing anchor opens the chapter start.
- `lastEntryID` updates as in "Carried over from Phase 1".
- `continuousPlayback` is on by default for every folder (`Bool`, default true), books and collections alike; the kind does not decide it.
- The session passes the `book` policy for books and gains `waiting`: the mini-player and the Lock Screen show that
  the next chapter has no audio. Audio installed for that chapter starts it when `playWhenReady` holds. Auxiliary
  chapters are skipped by continuous playback but stay in the list.
- "Convert to book" and "Convert to folder" in the folder's properties (decisions 9 and 10). Superseded 2026-12-19:
  to be removed.
- The [test book](#test-book-with-audio) and its debug actions.
- Check on an iPhone with the test book: the two chapters with audio play through with the screen locked and the
  auxiliary chapter skipped; the session waits at the chapter without audio and says so; installing its audio during
  the wait starts it. Also: resume from the book screen after reading another chapter, contents jumps, converting a
  book to a folder and back keeps its protection.

**Progress (2026-12-18).** Built and covered by unit tests (macOS app tests, `BookImport` and `SpeechAlignment`
package tests, macOS Debug and Release builds, iOS Simulator build with signing off: `CodeSign` fails on this machine
with or without these changes); nothing is checked on a device. What was done and chosen:

- **Book screen** (`FolderView` for `kind == .book`; logic in `Books/BookScreen.swift`, pure and tested): cover,
  title, `credits`, weighted progress, "Resume" with the chapter's title, then the contents tree. The contents come
  from `BookManifest.contents`, read only here. A target on a chapter the book no longer has is dropped; its item
  stays only to hold children that lead somewhere. With no manifest, undecodable contents or no target left, the
  screen shows the chapter list (`sortOrder`, `createdAt`, `id`). When contents exist, a segmented control switches to
  the chapter list, which is where auxiliary chapters (marked "Auxiliary") stay visible. A contents target resolves
  its anchor through the target chapter's projection only when tapped (`BookContents.offset`); the reader opens at
  that word (`startRange`, one character), and a missing anchor or an anchor at the start opens the chapter start.
  A converted folder (no manifest) shows the same header over the chapter list and keeps its editing toolbar,
  swipe actions and reordering. The library list and this screen load no `EntryContent`.
- **Progress** is `Σ renderedTextLength × read fraction / Σ renderedTextLength`. A chapter's fraction is 1 when it is
  finished, otherwise its saved text place over its length when that place was made in the text as it is; a chapter
  without a recorded length weighs nothing. Listening moves the text place only through current word timings
  (`recordPosition`), so a chapter with audio but no current timings does not advance the progress until it is
  finished.
- **`lastEntryID`:** `PlaybackSession` sets it (`noteListened`) when the user plays a chapter and when playback moves on
  (advance, Next, Previous, return to origin); the reader sets it on appearing through `session.noteReading` only
  when `playWhenReady` is false. Listening to 10, rereading 3, playback moving to 11: Resume opens 11. It is set for
  every folder, not only books, so a folder converted to a book resumes where it was last played. The date is the
  field's own (`setLastEntry`). `lastEntryID` syncs and is backed up (`SyncManifest`, `SyncEngine`, `BackupManager`).
- **Superseded for books (2026-12-19):** a book now has one reading place instead of `lastEntryID` and the chapters'
  own positions, and its progress is that place in the book; the rules above stay for collections. See
  ["A book's reading place"](books-plan.md#a-books-reading-place) and step 7 of
  [books-continuous-reading.md](books-continuous-reading.md#7-one-reading-place-for-the-book). Conversion between
  folder and book, and with it the converted folder without a manifest above, is to be removed.
- **`continuousPlayback`** is a plain `Bool`, true by default, for every folder: new folders and imported books start on and only the user turns it off. Import writes nothing; a conversion never touches it. Sync, backup and the properties sheet read and write it as a Bool; a record without it is a format error like any other missing key (a backup item without it is skipped as malformed). `continuousPlaybackUpdatedAt` stays optional: it drives the merge. No format version was raised and nothing handles older data (the developer deletes the store). Earlier text of this step, which set it at import, is superseded.
- **Session:** `State.waiting` holds the awaited chapter (`entryID` is that chapter, no player). The policy comes from
  the folder's kind: `book` for books (auxiliary chapters skipped, a chapter without audio waited for), `collection`
  otherwise. Waiting is entered by an automatic advance, by Next and Previous, and by playing a chapter without audio
  by hand; each keeps `playWhenReady`. "Audio installed" for the awaited chapter reloads it with `playWhenReady` kept;
  Pause while waiting clears it, so the arriving audio is loaded paused; Play while waiting sets it again; deleting the
  chapter ends in idle through the existing save observer; "audio removed" is ignored while waiting. A book never skips
  a chapter whose audio does not load: that is a failure the user sees (`loadFailed`), because skipping would make
  `NextEntry.choose` wait forever on the broken chapter. Next and Previous are offered when the neighbour is a chapter
  to wait for. Collections are unchanged.
- **Where waiting shows:** the mini-player ("No audio for this chapter yet", with play/pause for the wish), the reader
  when it shows the waiting chapter ("Waiting for this chapter's audio"), and Now Playing: the artist line reads
  "No audio yet · <book>" and the Lock Screen shows the session paused, since nothing plays.
- **Convert to book / Convert to folder:** a button in the folder's Edit sheet, applied with Save through
  `Folder.convert(to:)`, which changes `kind` only. Tests: protection, manifest, read-only chapters and
  `continuousPlayback` survive both ways; an ordinary folder turned into a book has no manifest and stays editable.
- **Test book** (`DebugFixtures/TestBook/`: `TestBook.epub`, `one.m4a`, `two.m4a`, `three.m4a`, and `make.sh`, which
  rebuilds them): chapters "The First Chapter" (audio), "A Side Note" (auxiliary), "The Second Chapter" (audio), "The
  Third Chapter" (no audio at first). The library's `+` menu has two Debug items, "Import Test Book With Audio" and
  "Install Audio for the Last Chapter", which call `DebugTestBook` (`#if DEBUG`) and `AudioLibrary.install`. Timings are
  built at install time, evenly (see [Test book with audio](#test-book-with-audio)). A Run Script build phase copies the
  four files into the bundle in Debug and removes the folder otherwise; the Release app has no fixture folder and no
  `DebugTestBook` strings. Unit tests read the fixture by path (`#filePath`) and play it through the session.
- **Formats:** no version raised: no stored format changed. (`lastEntryID`, `kind` and the other fields existed.)
- **Not done on purpose:** sync and backup of books (step 5), a long book (step 6), generation (Phase 4), styling
  (Phase 5). Nothing in the documents read as a requirement of compatibility between development builds.

Known limits:

- The contents row of a heading with children but no target is plain text. Contents rows do not mark finished chapters.
- Opening a contents anchor puts playback at that word through the reader's note navigation; with the fixture's even
  timings this is approximate. Superseded for books by continuous reading (2026-12-19): a contents anchor scrolls the
  book's reader there and never moves the audio ([books-continuous-reading.md](books-continuous-reading.md),
  decision 8).
- The Mac has no separate Lock Screen; Now Playing shows the same "No audio yet" line in the menu bar.
- The Edit sheet applies the conversion on Save, not at once.
- A waiting session lets the audio session go (`playWhenReady` stays) and takes it again in `load` when audio arrives,
  handling a failed activation as `play()` does. With the screen locked the app may be suspended while it waits.
  That is accepted in Phase 3: audio for a waiting chapter comes from the debug action or sync, with the app on
  screen; behaviour with background generation belongs to Phase 4. Tests check the release and the re-acquisition through
  `audioSessionHeld`, not the system's audio session.

Not verified on a device: two chapters with audio playing through on a locked iPhone with the auxiliary chapter
skipped; the session waiting at the chapter without audio and saying so on the mini-player and the Lock Screen;
installing its audio during the wait starting it; Resume after reading another chapter; contents jumps; converting a
book to a folder and back keeping its protection; an ordinary folder with continuous playback behaving as before.

### 5. Sync and backup of books

- Sync: documents and resources travel by hash and are never merged; an unchanged document is not sent again; the
  source file is not sent. Mutable book fields merge as other fields do. Deleting a book removes its source file
  and resources wherever they exist. A book arrives whole: its folder appears only after every document and
  resource has been received and verified.
- Backup as in [the data model](books-data-model.md#backup-of-document-entries): whole books, every document and
  resource verified by hash before restore, positions and notes with their text identity, the source file when
  present, never removing a local one.
- Remove the limits of [Intermediate builds](#intermediate-builds). No version is raised.
- Audio, as for any entry: a chapter has one current audio or none, generated or the user's, and it syncs and is
  backed up as the audio of ordinary entries is today, word timings with it. `localAudioState`, freeing space,
  `evicted`, a backup choice for audio and audio provenance are Phase 4a.
- Revisit `DeletionService.delete` for books before sync deletes one. A failed save now rolls the whole context back
  (`context.rollback()`), after loading everything the deletion cascades to, because SwiftData traps when it rolls
  back objects it has not loaded. That is safe only while the book and its notes are the context's sole unsaved
  changes; a merge would have tombstones and other records pending, which the rollback would discard. Deleting a
  book from sync needs its own save on a clean context, or another way that touches nothing else.
- Check on two devices: import on Mac, read and listen on iPhone, positions and notes moving both ways; restore a
  backup with a book into an empty store; interrupt a sync in the middle of a book (no partial book appears).

**Progress (built 2026-12-19, not committed when written; macOS app tests, `SpeechAlignment` package tests and the iOS
IPA build pass; nothing checked on a device).**

- **Book data.** `BookDataPayload` is the part of a book that is not a chapter document or a file: contents, the
  resource list, the source descriptor (format, hash, importer version) and the chapters' `sourceRefs`. It encodes with
  sorted keys, and its SHA-256 is `Folder.bookDataHash`, set at import and carried in the folder's sync record, so a
  sync with no changes never loads `BookManifest`. `sourceFileName` is local and not in it. No format version was
  raised; the store gained one optional field.
- **Sync, resources.** `bookdata:<folder>` (the payload), `bookres:<folder>:<hash>` (a resource file) and
  `doc:<entry>` (a chapter document). Each is checked against its hash when it arrives: the payload against
  `bookDataHash`, a resource against its name, a document against `documentHash`. The source file is never sent.
  Sending is decided by hashes alone: a peer without the folder gets the payload and every resource; a document goes
  when the peer lacks the chapter or its `documentHash` differs; a peer with the same hash gets nothing. A resource or
  document the sender lacks is announced with `unavailable:`. An ordinary entry this device lacks is taken even when
  the peer announces that its audio file is unavailable: the text arrives and the audio is missing here.
- **A book arrives whole.** A book folder this device lacks is a `PendingBook` that holds the peer's chapter records,
  their notes and the staged, verified files outside the library. When the payload, every document and every resource
  are in, the files go to `Books/Staging/<folder>/` and the folder, manifest, chapters (with documents), notes and
  the removal of local tombstones are saved in a context of their own in one save; then the directory is renamed
  (a failed rename is finished at launch, as for an import) and the reading place is merged. A hash that does not
  match, an `unavailable`, a failed save or the end of the connection drops the book: nothing of it is in the library.
  The cover may arrive first and is kept for the book. The chapters' audio and word timings arrive as for any entry:
  they are staged at once, and applied as an update after the book (a chapter that waits for them comes in with
  version 0, so the next sync asks again for what did not arrive).
- **A book here is never merged.** A folder or chapter that exists on both sides takes the peer's mutable fields as any
  folder or entry does (name, credits, cover, positions, `finishedAt`, the reading place). A different `bookDataHash` is
  logged and the local data stays. A chapter whose `documentHash` differs keeps its own document and the fields that
  describe it, in sync and in restore (logged); only a chapter this device lacks inside a book it has is fetched by
  hash. A book whose contents name a chapter the peer did not list is dropped whole, as restore refuses it. A chapter
  is never deleted by itself, only with its book.
- **Older books.** Books imported before this build have no `bookDataHash` and must be re-imported (or the store
  deleted) on every device before syncing or backing up.
- **Deleting a book.** A local deletion saves what is pending first, so its own save is the only change in flight and
  `context.rollback()` after a failure discards nothing else (`DeletionService.delete`); it writes tombstones for the
  book and its chapters. A deletion from a peer runs before anything else of the merge (`deleteBooksDeleted`), with
  `tombstones: false` (the peer's are imported by the merge), removes `Books/<folder>/` (resources and the source
  file) and the cover after the save; if it fails the book and its chapters are kept and none of its tombstones is
  imported.
- **Backup.** A book folder item carries `bookDataHash` and, in `books/<folder>/`, `data.json`, `resources/<hash>` and
  `source` when the device has it (`bookSourceSaved`); a chapter item has `doc_filename` in `documents/`. Backing up a
  book whose data, a resource or a document is missing or does not match its hash fails before an archive is made.
- **Restore.** Before anything changes, every chapter document, every book's data and every resource are checked
  against their hashes and each chapter its contents name must be in the archive; any failure refuses the whole backup
  with a message. Missing files of books go to staging before the merge; the merge attaches the manifest only to a
  folder that has none, keeps a local document of the same hash, and never replaces or removes a local source file (the
  backup's is restored only where the device has none). Positions, notes and the reading place merge as before, by
  their text identity. The files are moved into place after the save.
- **Audio file names (found first).** `TTSService` named generated audio after `persistentModelID.hashValue`, which
  differs between launches (Swift seeds hashing per process). Regenerating after a relaunch made a new file name and
  discarded the old file, so nothing was orphaned; the names were only unstable. It is now
  `tts-<entry id>-<first 8 hex of the audio hash>.m4a`: stable, but new audio never lands on the current file, so a
  failed save keeps the previous audio playable.

Tests (`KoroTests/BookSyncTests.swift`; the others updated): a book arrives whole with documents, resources and without
the source file; an incomplete book, an interrupted sync and a damaged document, resource or payload leave nothing; an
unchanged book is not sent again in either direction and a lost chapter alone is asked for by hash; notes, positions
and the reading place arrive with their text identity, and a place of another identity is not taken; deletion from a peer
removes files and the importing device's source file and leaves another folder's unsaved change; a failed deletion keeps
the book and rolls back nothing else; chapter audio and timings arrive before or after the book and a chapter whose
audio did not come is asked for again; a Markdown entry in a book-kind folder syncs as before; backup round trip into an
empty store with place, notes, positions and source file; a restore refuses a mismatched or missing document,
resource or payload and changes nothing; a restore never removes or replaces a local source file and keeps a newer local
place; a restore over the same book keeps its documents.

Checked on two devices by the developer (2026-12-19): sync of a book, after erasing both libraries. Not recorded as
checked: restore of a backup with a book into an empty store, a sync cut in the middle of a book over the real network,
and a restore of a large book's files.

### 6. A long book

Import a book of 200–300 chapters on an iPhone and record in
[the measurements](../experiments/books/MEASUREMENTS.md), for the book and for the library around it:

| Metric | |
|---|---|
| Time to open the library and the book screen | |
| Time to open a chapter, with and without word timings (decision 4) | |
| Peak memory during import | |
| Memory after scrolling the whole chapter list | |
| Whether the library's folder list loads any `BookManifest` (decision 5) | |
| Duration of a sync with no changes, and bytes sent | |

Thresholds are set after the first measurement. Fix what this finds before Phase 3 is closed.

**Progress (2026-12-19).** Measured on the Mac with *The Complete Works of O. Henry* (382 chapters), recorded in
[the measurements](../experiments/books/MEASUREMENTS.md#long-book) with the bench `experiments/books/LongBookBench`.
One finding needed a fix: sorting the chapters (`inLibraryOrder()` read the `@Model` keys inside the comparator) ran
several times per evaluation of the book screen, 296 ms in all. The keys are now read once, the book screen sorts
its primary chapters once per evaluation and finds a contents row's chapter in a dictionary: 21 ms. Import 0.7 s, a
chapter 2 to 13 ms, a sync with no changes 0.1 s, the library list loads no `BookManifest`. Not measured on an
iPhone: the developer closed the step on the Mac numbers. `Koro/Books/BooksPerf.swift` stays in the app (signposts
and log lines in the subsystem `com.koro.books`, category `books-perf`) for later measurements on a device.

## Tests

Unit tests (Swift Testing):

- Projection: Markdown projection equals `cleanText`; the reader's attributed string equals the projection for
  Markdown and documents; the public initializer computes the hash, accepts nested block ranges (a list inside a
  quotation) and rejects out-of-bounds ranges, ranges inside a surrogate pair, partly overlapping ranges and
  overlapping sibling text blocks; cache hits and misses by key.
- Text identity: a position or word timings of another identity are not applied; a formatting change that keeps the
  text keeps them. A note of another identity is re-anchored by its quote and nearby text, or kept unresolved
  without a verified match ([text identity](books-data-model.md#text-identity)).
- Import: atomicity on cancel and failure, staging kept when the rename after a successful save fails, staging
  resolved at launch both ways, ID replacement, resources verified
  by hash, a damaged chapter document.
- Book screen: resume rules, progress weighting, contents fallback, a missing anchor.
- What decides what: a book is created only by import and has a manifest; an ordinary folder never becomes a book;
  protection follows the manifest.
- Session: `waiting` transitions, the book policy end to end with the test book; `lastEntryID` is used only for
  collections; a book's reading place is saved apart from the audio positions of its chapters.
- Versions: handshake and backup header refuse each mismatched version before anything changes.
- Sync and backup round trips of a book, with a missing resource, a mismatched hash and an interrupted transfer.

On a device: the checks at the end of each step.
