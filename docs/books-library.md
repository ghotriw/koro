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
9. **What decides what.** Three independent properties, so a conversion never changes data:

   | Property | Decides |
   |---|---|
   | `Folder.kind` | The screen (book screen or folder list), progress, the default of `continuousPlayback` and the next-entry policy |
   | An imported `BookManifest` on the folder | Structural protection and ownership of resources |
   | `Entry` content kind | How the entry is read, and whether its content can be edited |

   A folder with an imported manifest protects its structure whatever its kind: adding, removing, reordering and
   moving single chapters are hidden. Renaming, the cover, `continuousPlayback` and deleting the whole folder stay.
   Document entries are read-only everywhere.
10. **Turning a folder into a book and back changes only `Folder.kind`.** An ordinary folder turned into a book has no
    manifest: it shows the chapter list instead of contents and stays editable. An imported book turned into a folder
    keeps its manifest, its protection and its read-only chapters; it only shows the folder list and uses the
    collection policy.

## Intermediate builds

Books exist from step 3, but sync and backup carry them only from step 5. Until then:

- Sync leaves out every folder with an imported manifest and its entries: they are not in the manifest sent to
  peers, and an incoming change never touches them. The sync screen says that books do not sync yet. Ordinary
  folders sync as before.
- A backup leaves out the same folders and their files, and the backup screen says so. A restore never creates a
  book from part of its data.
- Each format version is raised again by the step that changes that format incompatibly, not only at step 1. The
  versions of the store, the sync protocol, the backup format, the document schema and the projection are
  independent: one store recreation does not freeze the others.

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
ID, the rename is finished; otherwise the directory is an import that never committed and is removed. Until the
rename succeeds, the book reads its resources from the staging directory. Nothing outside `Books/Staging/` is ever
removed by this cleanup, and nothing is removed when the store fails to open.

## Test book with audio

Phase 3 must check book playback without Phase 4's generation. A test book in `KoroTests/Fixtures/` provides it:

- A small EPUB with four chapters: two consecutive chapters that will have audio, one without audio, and one
  auxiliary (`linear="no"`) chapter between them.
- Prepared audio and word timings for three chapters: the two with audio and the one without. They are made once
  with the current pipeline from the chapters' projected text and stored with the fixture (small files).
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
  `BookManifest`. **Audio identity of timings (decided after review):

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
- Structural protection (decision 9). Sync and backup leave books out (see [Intermediate builds](#intermediate-builds)).
- Until step 4 a book opens as an ordinary folder list.
- Check on an iPhone: import two control books, read chapters with notes, cancel an import halfway, kill the app
  during an import and relaunch. Two results are correct: no book and no staging directory, or the whole book with
  every resource and no staging directory left; sync and back up with a book in the library
  (the book is left out and the screen says so).

### 4. The book screen and book playback

- Book screen: cover, title, credits, contents tree, "Resume" (`lastEntryID` and its own position), progress weighted
  by `renderedTextLength`, the chapter list as a fallback when contents are missing or unusable. A contents target
  resolves its anchor through the target chapter's projection; a missing anchor opens the chapter start.
- `lastEntryID` updates as in "Carried over from Phase 1".
- `continuousPlayback` on by default for an imported book.
- The session passes the `book` policy for books and gains `waiting`: the mini-player and the Lock Screen show that
  the next chapter has no audio. Audio installed for that chapter starts it when `playWhenReady` holds. Auxiliary
  chapters are skipped by continuous playback but stay in the list.
- "Convert to book" and "Convert to folder" in the folder's properties (decisions 9 and 10).
- The [test book](#test-book-with-audio) and its debug actions.
- Check on an iPhone with the test book: the two chapters with audio play through with the screen locked and the
  auxiliary chapter skipped; the session waits at the chapter without audio and says so; installing its audio during
  the wait starts it. Also: resume from the book screen after reading another chapter, contents jumps, converting a
  book to a folder and back keeps its protection.

### 5. Sync and backup of books

- Sync: documents and resources travel by hash and are never merged; an unchanged document is not sent again; the
  source file is not sent. Mutable book fields merge as other fields do. Deleting a book removes its source file
  and resources wherever they exist. A book arrives whole: its folder appears only after every document and
  resource has been received and verified.
- Backup as in [the data model](books-data-model.md#backup-of-document-entries): whole books, every document and
  resource verified by hash before restore, positions and notes with their text identity, the source file when
  present, never removing a local one.
- Remove the limits of [Intermediate builds](#intermediate-builds); raise the protocol and backup versions.
- Check on two devices: import on Mac, read and listen on iPhone, positions and notes moving both ways; restore a
  backup with a book into an empty store; interrupt a sync in the middle of a book (no partial book appears).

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
- What decides what: protection follows the manifest, not the kind; conversion changes only `Folder.kind`.
- Session: `waiting` transitions, the book policy end to end with the test book, `lastEntryID` while reading another
  chapter.
- Versions: handshake and backup header refuse each mismatched version before anything changes.
- Intermediate builds: books are absent from the sync manifest and from backups until step 5.
- Sync and backup round trips of a book, with a missing resource, a mismatched hash and an interrupted transfer.

On a device: the checks at the end of each step.
