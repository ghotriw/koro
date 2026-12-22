# Book support plan

Status: **Phase 0 done** (2026-12-17). **Phase 1 done** and **Phase 2 done** in `Packages/BookImport` (2026-12-18). Data model accepted 2026-12-18. **Phases 3, 4a and 4b are built** (2026-12-22); the device checks noted in their tasks remain, and preparing models ahead (decision 13 of [books-live-speech.md](books-live-speech.md)) is not built. Phases 5 and 6 come after the MVP.

## How to use this document

This plan is meant to be implemented across many sessions.

- Read "Decisions" and "Invariants" before starting any phase.
- Tick a task only once it is built and verified. Note what was not verified.
- When a decision changes or an open question is settled, record it in "Decision log" and fix the affected sections.
- A phase that needs detailed design gets its own file in `docs/`, linked from the phase.
- Detailed checks live in [books-test-scenarios.md](books-test-scenarios.md). Each phase here keeps only its main "done when".

## Goal

Read and listen to whole books in Koro. EPUB is the first import format; more formats must not require changes to the reader, sync or backup.

### First version (MVP): phases 0–4

- Import an EPUB.
- See the book in the library with its cover and contents.
- Read it, with the position saved.
- Start listening from a chosen place.
- Move to the next chapter automatically.
- Generate lasting audio for selected chapters from the book’s audio screen.
- Continue on another device, including listening on iPhone to a book generated on Mac.

Footnotes are kept from import. In the MVP tapping a note reference shows the note in a read-only sheet, also when the note is in another chapter; ordinary internal links are stored but not followed.

After the MVP: background generation, partial chapter audio, images, tables, footnote popups and speech, full typography, re-conversion, other formats.

Non-goals for now: DRM-protected books, publisher-accurate layout, rendering the source file directly, editing books.

## Decisions

1. **Convert on import.** Books become Koro's own text format. Source files are not rendered at read time.
2. **A book is a `Folder` marked as a book; a chapter is an `Entry`.** A folder such as a podcast collection stays one item on the home screen, and so does a book.
3. **An imported chapter is a structured document.** Its text, ranges and anchors are derived from the document in one pass (`TextProjection`). Book text never passes through Markdown; Markdown stays the format of editable entries. See [books-data-model.md](books-data-model.md).
4. **Structure, contents, detached notes and source references are saved from the first import**, even though the reader and speech use them later. Otherwise every book would need re-conversion.
5. **The position in a book is a text position.** Audio time is an optimization on top of it.
6. **Continuing to the next entry is a folder setting**, on by default for books and off for other folders.
7. **Keep the source file** on the importing device and in its backups, and record the importer version. It is not synced in the MVP. Automatic re-conversion comes after the MVP.
8. **No background generation in the MVP.** Generation runs while the app is active. On a locked iPhone, playback stops at a chapter that is not generated yet and shows that it is waiting.
9. **No compatibility before the release with books.** Older libraries, backups and peers are not supported; formats change in place without raising versions, and the developer deletes the store when needed. See [AGENTS.md](../AGENTS.md) and [the data model](books-data-model.md#compatibility-before-release).
10. **Imported content is immutable in the MVP** and travels by hash. Chapters of an imported book cannot be edited; a later fix or re-conversion creates a new document revision.
11. **The MVP generates whole chapters only.** Starting from a chosen place generates the whole chapter, then plays from that place. Audio parts stay in the target model. Speaking on the fly, in chunks, comes after the MVP as Phase 4b.
12. **A book's audio is managed on a screen of its own**, opened from the book screen: the list of primary chapters with the audio of each, generation of several chapters at once, freeing audio on this device, and alignment with the user's files, one file chosen for each chapter. The reader keeps only Play. Per-chapter "Generate Audio…" and "Align with Audio File…" in the reader stay until this screen exists.
    - **A chapter's source** is the book's speech settings or a file the user chose for it. No per-chapter engine, voice or speed in the MVP.
    - **Speech settings: global, then the book.** A book takes the global engine, voice and speed at import and keeps them; changing the global setting later does not make any book's audio outdated. The book's settings sync.
    - **Four independent values per chapter**, any of which may hold at once: its source; what its current audio was made with (engine, voice and speed, or the user's file), stored with the audio, since `speechInputHash` cannot be read back; the job in the local queue; whether the file is on this device (`localAudioState`). The current audio stays playable until new audio replaces it; a failed job changes nothing.

## Invariants

Breaking any of these loses user data or desynchronizes highlighting.

- Word timings (`WordToken.nsRange`), notes, positions and block ranges use UTF-16 offsets in the entry's `TextProjection`: the main flow of a document, or `MarkdownTextHelper.cleanText` of a Markdown body.
- A stored coordinate is used as is only in the text identity it was made in: the same projection version and `renderedTextHash`. See [text identity](books-data-model.md#text-identity).
- The reader's attributed string equals the projection exactly. Styling never inserts or removes characters.
- Before the release, formats change in place and versions are not raised; data of earlier development builds is not kept. Sync checks the protocol, document schema and projection versions; restore checks the backup format, document schema and projection versions. Any mismatch refuses the whole sync or restore with a message before anything changes. The importer version is informational. See [versions](books-data-model.md#versions).
- A failure to open the store or a file never deletes data automatically.
- Clearing a value is distinguishable from never having set it.
- Freeing space on one device never removes audio on another.
- A derived or converted value keeps the date of the user action it came from, never the time of the sync or calculation.
- Seconds are used only with the audio they were measured in, for playback and for deriving a text position.
- Installed audio always has usable word timings: made for exactly that audio (`audioHash`) and for the entry's current text (projection version and `renderedTextHash`), with at least one word. `AudioLibrary.install` refuses audio without them before anything changes, and every source keeps the rule ([where it is kept](books-playback.md#audio-always-has-timings)). So every place in a text with audio has its second, and all audio plays by the same rules.
- Derived data never prevents opening a chapter. An invalid range drops its formatting, and damaged or missing contents fall back to the plain chapter list. A document that cannot be decoded shows an error for that chapter; the other chapters open.

## Data model

Names are proposals. The target architecture, formats and versions are in [books-data-model.md](books-data-model.md); this section lists what the MVP stores.

`Folder` (new fields):

| Field | Meaning |
|---|---|
| `kind` | collection (default) or book |
| `credits`, `language`, `folderDescription` | shared metadata; a credit is a name and a role such as author |
| `continuousPlayback` | play the next entry when one ends |
| `lastEntryID`, `lastEntryUpdatedAt` | which entry to resume in a collection; a book uses its reading place instead |
| book reading place | a book's one reading place: chapter, offset in that chapter, the chapter's text identity, one date (see "A book's reading place") |
| `contents` | tree of contents; targets point to an `Entry` and optionally an anchor in it |
| `sourceDocumentID`, `sourceFormat`, `sourceHash`, `importerVersion` | provenance |

`Entry` (new fields):

| Field | Meaning |
|---|---|
| content kind | Markdown (`body`), document or none; explicit, never inferred from the folder |
| `content` | to-one relationship to the chapter's content model: the document (versioned JSON) and, from Phase 3, the word timings; `documentHash` stays on the entry |
| `sourceRefs` | source href and fragment ranges; one chapter may have several |
| `renderedTextLength` | UTF-16 length of the main-flow projection, for book progress without loading every chapter |
| `tokensHash` | stored hash of `tokens`, so a sync does not load and hash every entry's word timings |
| `textOffset`, `textOffsetUpdatedAt` | current position in the rendered text and when the user set it (Phase 1) |
| `lastPositionAudioHash` | which audio `lastPosition` belongs to (Phase 1) |
| `finishedAt` | the chapter was played or read to the end |
| `localAudioState` | local only, never synced: see "Audio on each device" |

A book has hundreds of entries, and SwiftData loads a whole row when any of its properties is read. Therefore:

- Lists, the book screen and progress read only small fields (title, order, `renderedTextLength`, `finishedAt`), never `body`, `tokens` or `document`.
- Documents live in a SwiftData model of their own, reached through a to-one relationship; lists and the sync manifest never touch it. Inline `Data` and `.externalStorage` both load every document with a list, because chapters stay below the external storage threshold (see [the measurements](../experiments/books/MEASUREMENTS.md#storage-of-chapter-documents)).
- Word timings take about 1.1 MB per hour of audio (see the measurements), so a fully generated 60-hour book holds about 66 MB of them. Today `SyncManifest` hashes every entry's `tokens` on each sync; `tokensHash` replaces that. `tokens` is inline `Data` today, so any list or manifest pass loads it; Phase 3 moves it into the content model next to the document.

### Position and progress

This applies to every entry, in a book or not. The model arrives in Phase 1; saving a position while reading without audio arrives in Phase 3.

`textOffset` is the main position, a UTF-16 offset in the main-flow projection (the rendered body of a Markdown entry). No separate text node or block id is stored; the block is found from the offset. `lastPosition` (seconds) keeps playback exact while the audio is the same, and older peers keep sending it. Playback saves both together, with one date.


| Situation | Result |
|---|---|
| Text position is newer | Use it. Seconds are found from the word timings at `textOffset`. |
| Seconds are newer, their audio matches the local audio | Use them, and derive `textOffset` from the word timings. |
| Dates are equal, the audio matches | Use the seconds. |
| Seconds are newer or dated equally, their audio differs, is unknown or is not on this device | Use the text position. Never apply seconds to other audio. |
| Only seconds exist (an entry from before this model) | Keep the current behavior when the audio matches. |
| The same audio gets other timings, and the dates are equal | Derive `textOffset` again, unless it is at the end. |

"Audio matches" means `lastPositionAudioHash` equals the local `audioHash`. A record from an older peer has no `lastPositionAudioHash`, so its `audioHash` is stored as the position's hash, or an empty string if it has none. A local position saved before the field existed belongs to the audio the entry has.

`lastPositionAudioHash` is a hash, nil or an empty string. Nil means the audio the entry has: a position saved before the field existed or before the audio was hashed. It is replaced by that audio's hash before the entry takes other audio. An empty string means audio nobody can name, such as a peer's unhashed audio: such seconds are used with none and are not sent. `ReadingPosition` holds these rules.

A derived position takes the date of the position it came from, so a derivation never beats a newer position from another device.

**Keeping the place when audio changes.** Before stored seconds are replaced, or their audio is replaced or removed, derive `textOffset` from them if they belong to that audio and are newer than `textOffset`, or there is no `textOffset`. A `textOffset` with the same date is already their text form and is kept, so repeated voice changes without listening do not move the place. The playing session saves its position first. This one rule covers regeneration, alignment, sync, restore and removal, on the device that made the audio and on every device that receives it.

After the change:

| Situation | Result |
|---|---|
| Same audio (same hash), even with other timings | Keep the seconds. |
| New audio, the winning position has seconds for it | Keep them. |
| New audio, only a text position for it | Derive the seconds from `textOffset`. |
| Audio removed | Keep `textOffset`, clear the seconds. |

**Keeping the place when text changes.** `textOffset` belongs to the projected text. It survives any change that leaves that text the same: voice, speed, engine, Markdown formatting. An imported document does not change in the MVP; these rules matter for Markdown entries. When the rendered text changes, `textOffset` and its date are cleared on that device, so a position from a peer can fill them again. Seconds belong to the audio, not the text: they stay with audio that stays, such as a recording, and go with audio that the edit drops. Carrying a position over to edited text is deferred. A `textOffset` from a peer or a backup applies only when its text identity (projection version and `renderedTextHash`) matches the local one. Until `renderedTextHash` is stored, Phase 1 code compares `bodyHash`, which is stricter, as a change of formatting alone also changes it.

The word at a position is found by the range that contains the offset, or the nearest following one, then the nearest preceding one. Engines split words differently, so ranges are not expected to be equal. A position at the end of the audio is saved as `textOffset` at the end of the text, if the timings reach that far: no word may be left after the last timed one. With partial timings, a position past them is saved at the last timed word. It gives no seconds in new audio: playback starts over.

- Without audio, the chapter opens as text at that place.
- Opening or rewinding a finished chapter does not clear `finishedAt`. Only an explicit action does.
- A furthest-reached position is deferred. "Where I am" (the reading place), "how far I ever got" (deferred) and
  "did I finish" (`finishedAt`) are three separate things and are never mixed.

### A book's reading place

Decided 2026-12-19, after the continuous reader made a book read as one document. Built in step 7 of
[books-continuous-reading.md](books-continuous-reading.md); not checked on a device.

A book has **one reading place**, stored on the `Folder`: the chapter (`Entry` id), a UTF-16 offset in that
chapter's main-flow projection, the text identity of that chapter (projection version and `renderedTextHash`) and
one date. It is one value: sync and backup carry it whole, and the newer date wins whole; its chapter and offset are
never merged apart. It is not an offset in the book text, so nothing in another chapter moves it; the continuous
reader maps it through `BookTextMap`. It never points to an auxiliary chapter.

**Who owns what.** Each value has one job, and reading a book writes only the first:

| Value | Meaning |
|---|---|
| The book's reading place (`Folder`) | where the user is in the book |
| `textOffset` of a chapter | the text coordinate of that chapter's audio position |
| `lastPosition` of a chapter | the audio position in seconds, for its audio |
| `lastEntryID` (`Folder`) | the entry to resume in a collection; a book does not use it |

Reading a book never writes a chapter's `textOffset`: the chapter's position is the audio's, as in "Position and
progress" above, and choosing a place never moves it (decision 8 of
[books-continuous-reading.md](books-continuous-reading.md)). A collection keeps `lastEntryID` and each entry's own
position, as before.

**What moves it.** The reading place moves when the user reads or names a place, whether or not the chapter has
audio:

| Event | Reading place |
|---|---|
| A manual scroll stops | the place at the reading line |
| A contents item with an anchor | the anchor |
| A contents item without an anchor, a row of the chapter list | the chapter's start |
| Previous or next chapter | the chapter's start |
| A note | the note's start |
| Resume, opening after a relaunch | unchanged: the book opens at it |
| A font change | unchanged: the reader keeps the place it shows |
| Following playback | moves only by the playback rule below |

**Playback.** While playback holds the intent to play a chapter of the book (`playWhenReady`: playing, or waiting
for the next chapter's audio), the reading place follows it, and the user's reading elsewhere does not move the
place. It is saved with the session's own saves (every 15 seconds, pause, seek, chapter change), at the text
coordinate of the audio position. When the last primary chapter plays to its end, the place goes to its end. Paused or stopped, playback has no priority: reading moves the place as in the table.

**Moving between chapters** (decided 2026-12-21). A book is one whole, so a chapter heard halfway earlier does not
pull the listener into its middle. A chapter that playback reaches by itself, by Next or Previous, or from the
contents starts at its beginning, and the place it had before (its saved audio position and text offset) is
replaced by that start. Only "Resume" opens at the book's reading place. A move the user makes on screen asks
first when the position in the current chapter is 1% or more of it; below that it moves at once, and declining
changes nothing. See [books-playback.md](books-playback.md#manual-moves). Collections keep their saved positions.

**Three coordinates.** The *reading place* is stored on the folder and synced. The *shown place* is where an open reader
is, held only in memory, by the same events as the current chapter (decision 6 of
[books-continuous-reading.md](books-continuous-reading.md)): the target of the last explicit navigation (a contents
item, a note, previous or next chapter), the place at the reading line after a manual scroll stops, the place the
book opened at, the spoken word while following, and the same place across a font change. A short chapter at the
end of the book that never reaches the reading line is still the shown place once chosen. It usually equals the
reading place, but not after reading
while playback had priority (a chapter opened from the contents while chapter 3 plays, then paused from the
reader). The *audio position* is the session's and the chapter's. Its text coordinate is the word at its
seconds, the same place playback gives the reading place.
Two places are equal when both their chapter and their offset are.

**Which control does what.** The places may differ: listened to the middle of chapter 3, paused, read on to the end
of chapter 5. A chapter boundary changes none of this; the same holds for reading on within chapter 3.

| Control | Effect |
|---|---|
| Resume, reopening the book | Opens at the reading place. The reader follows playback only when the session holds a chapter of this book and the reading place equals the text coordinate of its audio position; otherwise it opens in free reading, even in the session's chapter. A playing book always follows. |
| Play anywhere, nothing read since the pause | Continues the session, at its exact seconds. |
| Play anywhere, after reading on while paused | Plays from the shown place, where the session already is: its chapter, at the seconds of the word there. |
| A tap on a word | Plays from that word. |

While the book plays, scrolling and navigation never move the audio. While it is paused they move it, so there is
one position (revised 2026-12-22, decision 8 of [books-continuous-reading.md](books-continuous-reading.md)).

**Where the book opens when the place does not apply.**

| Situation | Opens at |
|---|---|
| No reading place yet | the book's start |
| The place's chapter is gone | the book's start |
| The chapter exists, its text identity differs | that chapter's start |
| The chapter's document cannot be read here now | its placeholder; the place is kept as it is until the document is readable again |

An imported book neither loses chapters nor changes their text in the MVP, so the second and third rows are
safeguards. A place from a peer or a backup with another text identity is not taken; the local one stays.

**Progress** of a book is the reading place in the book: (Σ `renderedTextLength` of the primary chapters before the
place's chapter + the offset) / Σ `renderedTextLength` of the primary chapters. Going back to the start shows 0 %,
jumping to the middle 50 %, and the end of the last chapter 100 %. When the place does not apply, progress is
taken at the place the book opens at by the table above: 0 % at the book's start, the share of the chapters before
a chapter whose text changed.
`finishedAt` of chapters stays a mark of its own and is not part of the number. A collection keeps progress weighted
by `renderedTextLength` over its entries' own positions.

**No conversion between folder and book.** A book is always an imported document with a manifest, from any
supported format (EPUB today; FB2, Markdown with headings and others later, each split into chapters by the
importer); a folder holds entries: podcasts with transcripts, one's own texts. "Convert to Book" and "Convert to
Folder" are removed (decided and done 2026-12-19), so the reading place needs no rules for them.

### Reading and listening at once

The user can listen to one chapter while reading another. No second saved position is needed:

- In a collection, playback updates `lastEntryID`; reading updates it only when nothing is playing. In a book, the
  reading place follows the rules above.
- In the playing chapter, `textOffset` follows the audio.
- In a collection, another open entry remembers its own `textOffset` and does not affect "Resume".

Example: listening to chapter 10, rereading chapter 3 while playback moves to 11. "Resume" opens chapter 11. If the
user pauses in chapter 11 and then reads chapter 3, "Resume" opens chapter 3.

### Order and contents

- `sortOrder` defines the playback order. `contents` defines navigation.
- Imported books are protected from reordering and removing single chapters. Deleting the whole book is allowed.
- Contents targets use anchors, not offsets. Skip targets that point to a missing entry or anchor; the chapter list by `sortOrder` always works.

### Document and projection

The chapter document, its node kinds, detached notes, the projection rules and the versions are specified in [books-data-model.md](books-data-model.md). In short:

- A document is a versioned tree: containers, text blocks, inline content with marks, figures, tables, breaks. The first importer implements a subset; other structures keep their readable descendants.
- Detached notes are separate text scopes. In the MVP every subsystem uses only the main flow, except a read-only sheet that shows a note's text.
- Ordered list numbers are part of the projected text.
- `TextProjection` gives text, block and inline ranges and anchors in one pass, for Markdown and document entries alike. Each scope is cached by content kind, scope, `contentHash` and projection version.
- A note reference to another chapter shows the block at its target anchor in the same sheet; the reader does not navigate.

### Hashes

Keep these distinct. Add each when something first needs it.

| Hash | Answers |
|---|---|
| `bodyHash` (exists) | did the Markdown of a Markdown entry change |
| `documentHash` | did a chapter document change, including marks, links and resources |
| `contentHash` | `bodyHash` or `documentHash`, by content kind; with content kind, scope and projection version, the key of the projection cache |
| `renderedTextHash` | with the projection version, the text identity: are positions, notes, timings and ranges still valid |
| `speechInputHash` | is the generated audio still current: text, structure as it affects speech, voice, speed, engine |

The same visible text can need new audio, for example when headings gain pauses or footnote markers stop being spoken.

`speechInputHash` arrives in Phase 4 with text, voice, speed, engine and model version. Phase 5 adds the structure that affects speech. A running generation whose input changed is discarded.

## Data policy

| Data | Sync | Backup |
|---|---|---|
| Text, documents, contents, resources | always, by hash | always |
| Notes, position | always | always |
| Source file | not in the MVP; decided with re-conversion | when the device has it |
| Imported audiobook | always | always |
| Generated audio | always; freed per device | always |
| Word timings | with their audio | with their audio |
| Temporary generation files | never | never |

Existing entries keep their current backup behavior.

### Audio on each device

Two things are kept apart:

- **Which audio the chapter has** (`audioHash`, `fileSize`). Synced; freeing space does not change it.
- **Whether this device has the file** (`localAudioState`). Local only, never sent in the manifest.

| `localAudioState` | Meaning | Fetched from peers |
|---|---|---|
| available | the file is on this device | — |
| missing | the file should be here but is not (not yet received, lost, restored without audio) | yes |
| evicted | the user freed the space | only when the user asks |

Rules:

- Freeing space sets `evicted`. It does not bump the entry version, change `audioHash` or send a tombstone.
- A device never offers audio it does not have. A peer that needs the file and gets it from no one keeps the chapter readable as text and shows the audio as unavailable, instead of waiting.
- An entry update from a peer never deletes or fetches audio on an `evicted` device unless `audioHash` changed. If it changed, the old file is gone anyway and the state stays `evicted`.
- A backup holds a chapter's audio when the device that made it has the file. Restoring a backup without the file of a chapter that has audio (`audioHash`), freed or not yet received there, sets `missing` for that chapter; its text and position stay. A chapter that never had audio stays without audio.

Today `SyncEngine.stageOrApplyUpdate` fetches audio whenever hashes disagree and deletes local audio when an edited record has no hash and no size. Both paths must learn the states above before freeing space ships.

## Import architecture

A new package, `Packages/BookImport`, with no SwiftData or UI dependency:

```
source file → importer (per format) → BookDocument → manifest + chapter documents + resources + source refs
                                                       chapter document → TextProjection (shared) → text, ranges, anchors
```

- `BookDocument` is format-neutral: metadata, cover, contents, chapters as document trees, detached notes, resources.
- An importer only produces `BookDocument`. It never computes offsets and never writes Markdown.
- `TextProjection` is the only place that computes UTF-16 ranges. Its fixtures assert the projected text and ranges; reader tests assert that the attributed string equals the projection.
- The app turns the output into a `Folder` and its entries, all or nothing.

### EPUB rules

Read with `ZIPFoundation` (already an app dependency): `container.xml` → OPF → XHTML.

- **The spine defines the reading order and the content.** The contents (`nav` or NCX) define navigation and chapter boundaries. Text outside the contents is never dropped.
- XHTML is decoded once, by the XML parser. Character references are resolved there and the result is stored literally; no later stage decodes or escapes text again.
- A note is detached only when marked as footnote, endnote or rearnote (`epub:type` or `doc-footnote`/`doc-endnote` role) and referenced from the same chapter. `<aside>` alone is not enough. Notes in another file stay in that file's chapter; a reference marked as `noteref` keeps a qualified target to them, an unmarked one is an ordinary link.
- Define and test: no contents; `linear="no"`; several anchors in one file; text before the first contents link; nested contents; missing or repeated anchors; a chapter with only an image; non-breaking spaces and soft hyphens; hidden text.
- Encrypted fonts alone do not make a book DRM-protected. Report DRM only when the text cannot be read.
- Imported files are untrusted: reject paths that leave the extraction folder and bound the unpacked size.

## Phases

```
Phase 0 (research and design) runs alongside phases 1 and 2.
Phase 1 (continuous playback) ─┐
Phase 2 (book import) ─────────┴→ Phase 3 (books in library) → Phase 4 (speech) → 5 → 6
```

Phase 0 does not block phases 1 or 2. Its results are needed by Phase 3 (position, audio policy, storage) and Phase 4 (measurements and targets).

### Phase 0: Risks and design

Time-boxed. Measurements gather data; they have no pass thresholds.

Measurements are in [experiments/books/MEASUREMENTS.md](../experiments/books/MEASUREMENTS.md).

- [x] On an iPhone 14 Pro, with the app active: a 27-minute chapter generates in about 1 minute with Kokoro and with Phonon (about 27× playback speed), and takes about 29 MB per hour of audio. Peak memory does not depend on chapter length, because text is generated in chunks; throttling is known from earlier engine work.
- [x] A chapter of this length reads well in the reader.
- [x] One huge chapter ("Circe" from *Ulysses*, 4 h 14 min of audio): generated by Kokoro in about 12 minutes, one file and one token array work, the reader shows no slowdown. Technical audio segments are not needed in the MVP.
- [x] Temporary disk space: synthesis writes float PCM before encoding, about 350 MB per hour of audio (1.46 GB for "Circe").
- [x] Settle the position model and the audio policy above.

Out of scope: an earlier first sound. Today a chapter is generated whole before playback; speaking on the fly is Phase 4b, after its own measurement.

Phase 4 targets, from these results: no wait between chapters while the app is active; a chapter without audio waits about as long as today's generation of that chapter, with progress shown.

A book of 200–300 chapters is not measured here: building one by hand is costly, and after Phase 3 an import creates it. The storage rules in "Data model" remove the expected risk, and Phase 3 checks them.

Done when: the position model and the audio policy are settled and in the log.

### Phase 1: Continuous playback in folders

Useful on its own for existing folders, such as podcasts.

Design: [books-playback.md](books-playback.md).

- [x] Move playback ownership out of the reader screen. `PlaybackViewModel` is bound to one `Entry` and pauses when released. Built: one `PlaybackSession` owns the player, audio session and system controls (step 2), and leaving the reader no longer pauses it, with a mini-player and resume after a relaunch (step 4). Checked on Mac and on a locked iPhone (2026-12-18).
- [x] Apply the "Reading and listening at once" rules. Done for entries (step 4): another entry's reader shows its own position and does not take the session, and playback keeps the position of the playing entry. `lastEntryID` moved to Phase 3 ([books-library.md](books-library.md#carried-over-from-phase-1)).
- [x] Define session states: idle, preparing, playing, paused, waiting for generation, failed, finished. Built: idle, preparing, ready, failed and finished (step 5), with `playWhenReady` for playing and paused. Waiting moved to Phase 3 ([books-library.md](books-library.md#carried-over-from-phase-1)): the collection policy never waits.
- [x] Advance by `sortOrder`. A collection may skip entries without audio; a book never skips silently. Built (step 5): the shared order and a pure next-entry function with both policies; the session uses the collection one. Checked on Mac and on a locked iPhone (2026-12-18). Not verified: the book policy is tested as a function only and is wired to the session in Phase 3.
- [x] Define what happens when the user opens another entry or folder, audio is removed, the order changes, or the last entry ends. The reader must not jump away while the user is reading elsewhere. Defined in [books-playback.md](books-playback.md); audio replaced or removed is built (step 2), opening another entry or folder is built (step 4, checked on Mac), the rest is built in step 5 (reordering during playback, the last entry, entries that do not load). Checked on Mac and on a locked iPhone (2026-12-18). Not verified on a device: entries whose audio does not load, which unit tests cover.
- [x] Add `continuousPlayback` and `finishedAt`. Today the position returns to zero at the end, so a finished entry looks unstarted. Partly done: the fields with their dates, sync and backup (step 1); the toggle in the folder's properties, check marks, "Mark as unfinished" and setting `finishedAt` with the position at the end (step 5). Checked on Mac and on a locked iPhone (2026-12-18).
- [x] Save the position during playback, not only on leaving the reader or going to the background. Built (step 4): the session saves every 15 seconds of playback, on pause, seek, entry change, before its audio is replaced and in the background, only when the position changed, with decoded timings cached. Checked on Mac at 1× and 1.75× and by killing the app on a locked iPhone (2026-12-18).
- [x] Position model: add `textOffset`, `textOffsetUpdatedAt` and `lastPositionAudioHash`, and keep the place when audio changes, as in "Position and progress".
- [x] Previous and next in the app and in system playback controls. Built (step 6): `PlaybackSession.next()` and `previous()` buttons in the reader's player bar and `next` and `previous` system commands, Previous never restarts the current entry; Previous on the first and Next on the last entry are disabled. Checked on Mac and on an iPhone (2026-12-18): headphone double and triple presses move between entries without losing the place. The Lock Screen shows the skip buttons, not next and previous, when both are offered. Not verified: Next and Previous from the Mac's Now Playing controls and media keys, and a damaged entry on a device.
- [x] Choose how new fields converge after passing through an older peer (see "Sync and backup"), and apply it to `continuousPlayback` and `finishedAt`.
- [x] Sync and backup for the new fields between current builds. Migration of older libraries and sync with older builds are no longer required (decision 9). Sync checked on two devices.

Done when: a folder plays through on a locked iPhone when its audio exists, resumes correctly after the app is killed, and keeps the place after the audio is regenerated, here or on another device.

### Phase 2: Book import

Design: [books-data-model.md](books-data-model.md).

- [x] Specify `BookDocument`, the chapter document v1, contents, detached notes and source references, with their versions.
- [x] `TextProjection` v1 and fixtures (surrogate pairs, combining characters, right-to-left text, whitespace, ordered lists with a start number, repeated note references, image-only chapters), before the importer.
- [x] Versioned JSON codec through `Codable`; documents round-trip to identical text, ranges and anchors.
- [x] Choose the physical storage of documents after a short measurement on one or two real books: a SwiftData model of its own, reached through a to-one relationship.
- [x] EPUB importer with small fixtures, including marked and unmarked `<aside>`. Package only: not connected to the app yet.
- [x] Try several real books early and record what broke. The report test (`KORO_EPUB_PATH`, an absolute path to a file or a folder) passed on 39 EPUBs of the control set and three from Project Gutenberg: no text lost or duplicated, including books with detached notes and contents nested up to four levels. It found that `XMLParser` silently drops an undeclared entity under a DOCTYPE; the importer now rejects any unknown named reference itself. Expected losses: `sup` and `sub` formatting, tables, `li value`.

Done when: on the control books, no text is lost or duplicated compared with the spine, and the chapter order is right.

### Phase 3: Books in the library

Design and steps: [books-library.md](books-library.md).

- [x] New `Folder` and `Entry` fields not already added in Phase 1, with an explicit content kind. Done in step 1 ([books-library.md](books-library.md#1-data-model-and-versions)), checked on a Mac and an iPhone (2026-12-18).
- [x] Move the reader, notes, position and speech input onto `TextProjection` (`ReaderView`, `NoteAnchoring`, `TTSService` and `displayedText` read `body` directly). Done in step 2 ([books-library.md](books-library.md#2-projection-for-every-entry)); covered by unit tests, not checked on a device.
- [x] Reader builds book chapters from the document; tapping a note reference shows the note in a read-only sheet, including a note in another chapter. Ordinary internal links are not followed. Done in step 3 ([books-library.md](books-library.md#3-import-and-the-chapter-reader)); not checked on a device.
- [x] Store the text identity (projection version, `renderedTextHash`) on entries, with positions, notes and word timings, and check it before using their coordinates. Word timings also record their audio identity; only timings current in both are used for highlighting and for converting between seconds and text. Done in step 2; covered by unit tests, not checked on a device.
- [x] Import flow with progress, cancel and clear errors; atomic; keeps the source file. Done in step 3; not checked on a device.
- [x] Book screen: cover, credits, contents, resume, progress. Done in step 4; not checked on a device.
- [x] Text position: saved while reading and restored in the reader without audio, on the Phase 1 position model. Done in step 2; covered by unit tests, not checked on a device.
- [x] A book's one reading place, as in ["A book's reading place"](#a-books-reading-place): saved while reading in any chapter, with or without audio; followed by playback; synced and backed up as one value with its text identity; progress from it. Design: decision 7 of [books-continuous-reading.md](books-continuous-reading.md); step 7 there. Built 2026-12-19 and covered by unit tests; sync and backup carry the value, and an imported book now travels in both (step 5); not checked on a device.
- [x] Remove turning a folder into a book and back (built in step 4, `Folder.convert(to:)`): a book is always an imported document (decided 2026-12-19). Done in step 7. Folds decisions 9 and 10 of [books-library.md](books-library.md) into one rule.
- [x] Protect imported books from structural edits. Done in step 3.
- [x] Fall back to the chapter list when contents are unusable. Done in step 4.
- [x] Sync: documents and resources travel by hash and are never merged; the source file is not synced; mutable book fields merge as other fields do; deleting a book removes its source file wherever it exists. A book arrives whole or not at all. Done in step 5 ([books-library.md](books-library.md#5-sync-and-backup-of-books)); covered by unit tests; sync of a book checked on two devices by the developer (2026-12-19).
- [x] Backup of document entries as in [the data model](books-data-model.md#backup-of-document-entries): whole books, verified by hash before restore, positions and notes with their text identity. A restore without the source file keeps a local one. Done in step 5; covered by unit tests; not checked on a device.
- [x] Do not hold a book's resources in memory whole: `BookDocument` refers to an archive entry, and the app extracts each resource while saving, one at a time, and verifies it against its hash. Done in step 3.
- [x] Reading order and `linear="no"`: a chapter the source marks as auxiliary (`isPrimary == false`) stays visible in the chapter list, and continuous playback skips it. Import keeps `isPrimary` and the chapter stays in the list (step 3); the skipping comes with the `book` policy, done in step 4 (not checked on a device).
- [x] Store `tokensHash` and use it in the sync manifest. Done in step 1.
- [x] The chapter content model: the document and the word timings, moved out of `Entry` through a to-one relationship. Lists, the book screen, progress and the sync manifest never touch it. Done in step 1 (`EntryContent`).
- [x] The sync handshake declares the protocol, document schema and projection versions; the backup header declares the backup format, document schema and projection versions. Any mismatch refuses the whole sync or restore with a message. The importer version is informational. Done in step 1; refusal of an older peer and of an older backup checked on devices (2026-12-18).
- [x] From Phase 1: `lastEntryID` and `lastEntryUpdatedAt`, updated by playback, and by reading only when nothing plays. Done in step 4; not checked on a device.
- [x] From Phase 1: the `waiting` session state, and the session passes the `book` policy (`NextEntry.choose`, already tested as a function) for books. Done in step 4; not checked on a device.
- [ ] From Phase 1: check on devices that the place survives regeneration from the middle of an entry, here and on a second device after sync (step 2 of [books-library.md](books-library.md)).
- [x] Continuous reading: a book reads as one scroll across its primary chapters (auxiliary ones open in a read-only sheet), with storage, notes and audio still per chapter and one reading place for the book (step 7). Design and steps: [books-continuous-reading.md](books-continuous-reading.md). Built 2026-12-19 (steps 1–4); used on a device by the developer with nothing found, the step 5 list not worked through item by item.

Done when: a book can be read across weeks and two devices without losing the position, and a book of 200–300 chapters opens, shows progress and syncs without visible delay.

A long book (step 6 of [books-library.md](books-library.md#6-a-long-book)): measured on the Mac with a book of 382 chapters and fixed (the book screen 296 → 21 ms); not measured on an iPhone, closed on the Mac numbers (2026-12-19).

### Phase 4: Speech generation and audio

The largest risk. Design it separately, using the Phase 0 results, in its own document when the phase starts. Three sources of audio share one screen and the book's settings (decision 12): whole-chapter generation and alignment with the user's files make lasting audio (4a); speaking on the fly makes temporary audio (4b, after the MVP).

#### 4a: Queue and the book's audio screen

Design: [books-speech.md](books-speech.md).

- [x] Persistent queue that survives relaunch and retries only what failed. Generation and alignment of chapters go through it. It is local: neither jobs nor chosen files sync; their result, the audio, does. Rules: Step 3 (2026-12-19) built `AudioJob` and `AudioQueue` with intents, origins, priorities, the check before start, install checks, relaunch, background and the ahead window; unit-tested with fake speech. The audio screen and alignment use it since steps 5 and 6; Phase 4b removed the ahead window and Play's jobs. The background hook on iOS and a real interruption of generation are not checked on a device.
  - A job follows the chapter's source (decision 12).
  - A chapter with a file chosen for it is never generated automatically, by generating ahead or by Play.
  - Play in a chapter whose file is being aligned waits for it; one whose file cannot be read shows the error.
  - The chapter the user is about to listen to goes before the rest of the queue.
  - A chapter has at most one job: pressing Play or Generate again does not add another.
- [x] Book speech settings (engine, voice, speed), taken from the global ones at import and synced. Built 2026-12-19 (step 1): `Folder.speechSettings`, one date, merged in sync and backup. Unit-tested; not yet checked between two devices.
- [x] Store what a chapter's audio was made with (engine, voice and speed, or the user's file) with the audio, and sync it with the audio. Built 2026-12-19 (step 1): `Entry.audioOrigin` replaces `importedAudio`, set by generation, alignment, archive import and the test book; synced and backed up. Unit-tested; not yet checked between two devices.
- [x] The book's audio screen: the book's settings at the top; for each primary chapter its source, its current audio and the job or local state (queued, generating or aligning with progress, outdated, freed on this device, failed). Select chapters; generate the selected ones, all of them, or from a chapter to the end; free audio on this device. Only generated audio can be freed: the user's audio may exist in one copy only. Step 5 (2026-12-19) built the screen (`BookAudioView`, opened from the book screen's toolbar): the book's voice and speed with the model's download row, each chapter's source, audio, status and job, selection, Generate selected, all and from here to the end with a confirmation when audio is replaced, Generate Again, Cancel queued jobs, Retry, Use the Book's Voice. The logic is unit-tested. Choose File and Align came in step 6, Free audio and fetching freed audio in step 7. The screen was used and revised by the developer (2026-12-20).
- [x] Alignment with the user's files: each chapter row has its own file picker; the user picks the file for each chapter, nothing is matched or sorted automatically. The file is copied into Koro's storage when chosen, so a queued job does not depend on Files or iCloud after a relaunch. "Align" queues every chapter with a chosen file through the existing single-chapter alignment. Files that do not match the chapters are not supported. Step 6 (2026-12-19) built it: Choose File… copies the file into `AudioJobs/` after a space check and records it (a new file id for every choice, the earlier copy removed once the job that may read it ends); "Align" queues every chapter with a chosen file as a batch job of intent *align*; each job runs the existing single-chapter alignment inside its turn in `SpeechWork`, with the install checks of decision 14, and removes the file and its copy when it succeeds. Unit-tested with a fake aligner. Not run with a real audio file and the real aligner through the queue, and not looked at on a device.
- [x] Remove "Generate Audio…" and "Align with Audio File…" from the book reader once the screen exists; the reader keeps Play. Step 6 (2026-12-19) removed Generate, Regenerate, Align and Realign from the book reader, which now keeps Play (since Phase 4b, a chapter without audio is spoken on the fly). The entry reader keeps its commands. Not looked at on a device.
- [x] `speechInputHash`: stored with generated audio; outdated audio is marked, not deleted. Step 1 (2026-12-19) stores the hash in the origin and decides outdated audio (`Entry.hasOutdatedAudio`); unit-tested. The audio screen shows it as "Outdated" (step 5).
- [x] Start listening from a chosen place: generate the whole chapter if needed, then play from that place. No partial or tail generation in the MVP. Step 4 (2026-12-19) built it in the session: Play from a place in a chapter without audio keeps that place as the book's reading place while it waits and seeks to it by the new timings when the audio arrives; unit-tested with fake speech. Replaced in Phase 4b: Play speaks the chapter on the fly from the chosen place and generates no file.
- [x] One active audio version per entry, in the existing fields; the `AudioVersion`/`AudioPart` target model stays in [the data model](books-data-model.md#target-model-audio-versions-and-parts).
- Phase 4a step 4 implemented automatic generation of the next two primary chapters. Phase 4b removes
  that policy and its *ahead* jobs. Auxiliary chapters still open outside continuous reading.
- [x] In the background, finish or pause generation safely; on return, resume the queue. Playback waits at a chapter that is not ready and says so. Built: `ContentView` suspends and resumes `AudioQueue`; a chapter without audio is spoken on the fly since Phase 4b. Interrupting a real generation is not recorded as checked on a device.
- [x] Failures: generation error, not enough space. Check free space before starting a chapter, counting the temporary PCM file (about 350 MB per hour of audio). Step 2 (2026-12-19) checks the space before a job starts (`SpeechSpace`, `SpeechWork.Failure.notEnoughSpace`); unit-tested, the estimates are not yet compared with a real chapter on a device.
- [x] Progress covers the final M4A encoding too; today it stays at 99 % for about a minute on a four-hour chapter. Built 2026-12-19 (step 2): synthesis counts for 90 %, encoding for the last 10 % by the time the encoder has written (`AudioConverter` progress). Not yet measured on a device.
- [x] `localAudioState` and the sync changes in "Audio on each device". Step 1 (2026-12-19) added the field, set by install and removal. Step 7 (2026-12-19) built the rest: `AudioLibrary.free` and `requestFetch`, Free and Fetch on the audio screen, the state set by sync and restore (a backup now carries the identity of audio whose file it lacks, and restores it as `missing`), and the fetch of a missing file by `wantsAudio` in the entry record (decision 19 of docs/books-speech.md). Unit-tested with two simulated devices; not tried between two real devices, nor with a four-hour chapter.
- [ ] Transfer of generated audio between devices. Built as part of sync (step 7); left open until tried between two real devices with a long chapter.
- [x] Check audio file naming. `TTSService` named files after `persistentModelID.hashValue`, which differs between launches; no file was orphaned (the replaced file is discarded) but the names were unstable. Fixed 2026-12-19: `tts-<entry id>-<first 8 hex of the audio hash>.m4a`.

Done when: with the app active, listening on an iPhone meets the Phase 0 targets for each engine, a book generated on Mac plays on iPhone, and a book aligned chapter by chapter with the user's files plays with highlighting.

#### 4b: Speaking on the fly (after the MVP)

Play in a chapter without a file here speaks it on the fly, from the chosen place, and keeps nothing. Design (draft, 2026-12-21): [books-live-speech.md](books-live-speech.md). It is a second consumer of the existing synthesis inside the existing playback session; lasting audio comes only from 4a's generate commands, and 4a's generate-ahead is removed.

- [x] Both engines ran without GPU access on a locked iPhone 14 Pro for 20 minutes each during playback.
  Kokoro sustained 11.34× real time and Phonon 9.05×. See [measurements](../experiments/books/MEASUREMENTS.md#locked-screen-continuous-synthesis).
  The developer later checked speech on the fly with the screen locked on a device: it works (reported 2026-12-22;
  engine, duration, heat and battery not recorded).
- [x] Decide whether chunks are kept, and whether a chapter listened to the end becomes lasting audio (relates to partial chapter audio in Phase 6). Decided 2026-12-21: nothing streamed is kept, and listening never makes lasting audio. The chapter's audio is made only by the generate commands.
- [x] Highlighting and the position from the stream's word timings; the reading place stays a text position (decision 5). Phonon's words must be mapped to the text as they arrive (decision 7 of the design). Built 2026-12-21 (steps 2 and 3c); highlight range, seeking and saved offset checked on an iPhone 14 Pro with both engines.

### Phase 5: Presentation and pronunciation

- [ ] Reader styles for headings, quotes, lists, verse and code, on iOS and macOS. Done early, during Phase 3 (2026-12-18); not checked on a device. The document has no verse or code blocks yet, so only headings, quotes and lists are styled.
- [ ] Speech uses the structure: pauses and unspoken ranges, with mapping from spoken text back to displayed offsets.
- [ ] Add the structure that affects speech to `speechInputHash`.

Done when: a heading and a quote look and sound distinct, and highlighting stays aligned.

### Phase 6: Rich content

- [ ] Images, footnote popups with selection and notes, following internal links with a way back, tables (readable fallback first).
- [ ] Search within a book, including detached notes.
- [ ] Partial chapter audio: audio parts with explicit coverage (target model in the data model).
- [ ] Re-conversion that carries over notes and positions, including split or merged chapters. Needs its own design.
- [ ] More importers (candidates: FB2, Markdown with headings, HTML articles, long plain text, DOCX). Each splits its source into chapter documents with contents, as the EPUB importer does; this is also how one's own texts become a book.
- [ ] EPUB with an existing audiobook through the current alignment pipeline; EPUB 3 media overlays. Alignment of a whole book, one file per chapter, moved to Phase 4a.
  - Done: aligning one chapter to an audio file (`Align with Audio File…`). The transcript is the chapter's main-flow text, so word ranges are its UTF-16 coordinates; the text is never replaced. Audio installs with the text identity. Not checked on a device: seeking and word highlighting after alignment.
  - Done: realigning an entry that already has audio (`Realign with Audio File…` in More). The service remembers the entry's audio at the start and refuses to save if it changed meanwhile. The old file is replaced by `AudioLibrary.install`. Not checked on a device.
  - Left: EPUB 3 media overlays. Alignment of a book chapter by chapter is in Phase 4a; one audiobook whose files do not match the chapters is not supported.

### Later: background generation

Not scheduled, but speaking on the fly on a locked iPhone (Phase 4b) depends on it. Today the hybrid Metal generator is already disabled when the app is not active (`TTSService.appIsActive`, `KokoroPipeline.hybridGenerator`), but other models still load with `.cpuAndGPU`. Candidates: CPU and Neural Engine only in the background, or `BGContinuedProcessingTask` with background GPU access (iOS 26).

Measure for each engine before designing:

| Scenario | Kokoro | Phonon |
|---|---|---|
| App active | | |
| Playing and generating at once | | |
| Screen locked during playback | | |
| Locked in the middle of a generation | | |
| Two hours of background playback while following chapters generate | | |
| Returning to the foreground | | |

## Sync and backup

The existing mechanism stays. Each kind of data gets its own conflict rule. Peers with another protocol, document schema or projection version are refused, so the rules cover only current builds.

- Immutable content (chapter documents, resources) travels by hash and is never merged. An unchanged document is not sent again. The source file is not synced in the MVP.
- Positions, notes and word timings carry their text identity; a mismatch is handled as in [text identity](books-data-model.md#text-identity).
- Derived data (projections, indexes, temporary audio) is rebuilt locally and never synced or backed up.
- Mutable content and metadata follow `version` and `updatedAt`, as now.
- Position merges by its own date, as `lastPosition` does, and never bumps the book or entry version. Text and audio positions combine as in "Position and progress". Seconds are sent only when their hash equals the record's `audioHash`.
- Audio availability is per device; see "Audio on each device".
- A backup with another backup format, document schema or projection version is refused with a message before anything changes. Document entries follow [their backup rules](books-data-model.md#backup-of-document-entries).

### Older peers

Phase 1 was built while older peers were still supported: its dated fields converge through an older peer, and positions handle peers without `lastPositionAudioHash`. That code stays as implemented. Since decision 9, new fields add no rules for older peers, and the known limit of older peers applying seconds of other audio is moot.

### Fixed: backup positions

Phase 1 changes part of this: restoring other audio keeps the place through `textOffset` instead of dropping it.

Fixed 2026-12-17. Backups now save `lastPositionUpdatedAt`, and restore merges the position by its own date, whether or not the entry itself is restored. Seconds apply only to the audio they were measured in: backups save the entry's `audioHash`, restoring other audio drops the local position, and a backup position for other or not yet hashed audio is ignored. A backup without a position keeps the local one; a cleared position (a date without seconds) for the same audio keeps its date in an entry without a position, so an older one cannot return by sync. Backups made earlier count their position as of the entry's date, and only when the entry itself is restored.

## Known limits of peer sync

Found in the review of 2026-12-22 and left as they are, because iCloud sync is planned to replace peer sync:

- Switching sync off, or a stale connection being replaced, while a book arrives leaves the half-received book staged in
  memory and in temporary files, and other peers do not reach "Synced". Restarting the app clears it.
- A chapter whose audio was freed on the sending device before the book's first sync to another device stays without
  audio there, and later changes to its record do not arrive. The text does. Sync the book before freeing its audio.

## Open questions

- What kinds of books matter most? Technical books make code, tables and formulas more urgent.
- Sync source files between devices? Not in the MVP; decide with re-conversion.

## Decision log

- 2026-12-17: initial decisions (convert on import, folder as book).
- 2026-12-17: after review: structure from first import, text position, MVP boundary, spine order, phase dependencies.
- 2026-12-17: playback wins over reading for resume; imported books are structurally read-only; `speechInputHash` moves to Phase 4.
- 2026-12-17: after second review: no background generation in the MVP; rules for combining text and audio positions; local audio states (available, missing, evicted); per-data backup policy; new-field convergence chosen in Phase 1; many-chapter performance measured in Phase 0; Phase 4 targets come from Phase 0.
- 2026-12-17: first Phase 0 measurement on iPhone 14 Pro: about 27× playback speed for both engines, about 29 MB per hour; ordinary chapters need no technical audio segments; an earlier first sound is out of scope.
- 2026-12-17: "Circe" measured (4 h 14 min of audio in about 12 minutes): no technical audio segments in the MVP; huge chapters wait for whole-chapter generation and need about 12× the audio size in temporary space.
- 2026-12-17: no separate many-chapter measurement in Phase 0; instead lists never read large fields, `structure` uses external storage, `tokensHash` is stored, and Phase 3 checks a 200–300 chapter book.
- 2026-12-17: Phase 0 closed: the position model and the audio policy are accepted as written. Backup positions fixed.
- 2026-12-17: the position model moves from Phase 3 to Phase 1, for every entry, so regeneration and sync keep the place. Equal dates resolve by audio; positions are tied to their audio and text; a position keeps the date of the user's action when its audio is replaced.
- 2026-12-18: data model accepted ([books-data-model.md](books-data-model.md)):
  - No compatibility with older libraries, backups or peers until the first public release with books. An incompatible change raises a format version and may recreate the store; data is never deleted automatically on an error. `AGENTS.md` updated.
  - Separate versions for the sync protocol, backup format, chapter document, projection and importer.
  - An imported chapter is a structured document; book text never passes through Markdown. Markdown stays for editable entries.
  - An entry's content kind (Markdown, document, none) is explicit, never inferred from the folder.
  - `TextProjection` gives text, ranges and anchors in one pass for every entry, cached by `contentHash` and projection version. The reader's attributed string equals it.
  - Detached notes are separate scopes in the document; the MVP uses only the main flow, plus a read-only note sheet. `<aside>` alone does not make a note.
  - Ordered list numbers are part of the projected text.
  - Imported content is immutable in the MVP and syncs by hash; chapters cannot be edited, which answers the open question on fixing conversion errors.
  - Contents targets use anchors. `structureHash` becomes `documentHash`; `author` becomes `credits`.
  - Documents are versioned JSON; their physical storage is chosen in Phase 2 after a short measurement.
  - The MVP generates whole chapters only, with one active audio version per entry. `AudioVersion`/`AudioPart` stay the target model.
  - Collection metadata (credits, description, language) is shared by books and podcasts; podcast features stay out of the MVP.
- 2026-12-18: clarifications after review of the data model:
  - Nested formats are versioned independently. The sync handshake and backup header declare the document schema and projection versions; any mismatch refuses the whole sync or restore. The importer version is provenance only.
  - The projection cache key is content kind, scope, `contentHash` and projection version.
  - Positions, notes and word timings are portable only within one text identity (projection version and `renderedTextHash`), for Markdown and document entries alike; `documentHash` no longer decides it.
  - Backup of document entries: whole books, verified by hash before restore, positions and notes with their text identity.
  - The source file is not synced in the MVP; it stays on the importing device and in its backups. Decided with re-conversion.
  - MVP links: note references, including to another chapter, open a read-only sheet; ordinary internal links are stored, not followed.
  - XHTML is decoded once by the parser and stored literally.
- 2026-12-18: sync checks the protocol, document schema and projection versions; restore checks the backup format, document schema and projection versions; the importer version is informational. Word timings are used for highlighting and for converting between seconds and text only when their audio and text identity both match. A restore without the source file keeps a local one.
- 2026-12-18: EPUB importer v1 in `Packages/BookImport` (rules in [books-data-model.md](books-data-model.md#epub-import)):
  - One chapter per spine item; contents items target anchors inside it. `linear="no"` documents keep their place and are marked not primary.
  - No-break spaces are stored as written; soft hyphens are removed, with their number in the report. Hidden text is omitted and reported. Notes link the same chapter by any link, another chapter only by a marked `noteref`.
  - A document that does not parse fails the import with its path; a damaged contents file does not. The XHTML 1.0 named entities are expanded before parsing, and the DOCTYPE stays as written.
  - `BookDocument` carries temporary chapter and resource IDs, resources with their bytes, source references and a source descriptor; an import also returns a report of losses.
- 2026-12-18: chapter documents live in a SwiftData model of their own, reached from the entry through a to-one relationship; inline `Data` and `.externalStorage` load every document with a list, files per chapter need their own sync and atomicity code. Word timings move into the same model in Phase 3. Phase 2 is done.
- 2026-12-18: Phase 1 closed. `lastEntryID`, the `waiting` state and the book policy in the session depend on books and move to Phase 3. The regeneration part of its "done when" rests on the position model checks of step 3 (regeneration and realignment on an iPhone); regeneration followed by sync to a second device is not recorded as checked, so that check is an open Phase 3 item.
- 2026-12-18: XHTML parsing settled: `XMLParser` alone. It read all 42 control and Project Gutenberg books once the importer expanded named entities itself; a tolerant HTML parser is added only if a real book needs it.
- 2026-12-18: Phase 3 order and decisions drafted in [books-library.md](books-library.md): a projection for every entry before books reach the reader, word timings and documents in one content model, book data in a model of its own, resources as files named by hash.
- 2026-12-18: after review of the Phase 3 draft: the store is recreated explicitly after a warning, with no migration and no restore of older backups; step 1 adds every Phase 3 field so one recreation is likely, not guaranteed. Until books sync and back up (step 5) they are left out of both, with a message, and each format version is raised by every incompatible change. A test book with prepared audio checks book playback without Phase 4. Structural protection follows the imported manifest, not `Folder.kind`.
- 2026-12-18: Phase 3 design accepted ([books-library.md](books-library.md)) after a second review: a failed rename after a successful import save keeps the staging files and retries at launch; projection block ranges may nest along the block tree but never overlap partly; the test book carries audio for three chapters and lives outside both targets, bundled in Debug only; returning to the previous build needs a backup that build made before updating.
- 2026-12-18: Phase 3 step 1 done: book fields and models, `EntryContent` with the word timings, `tokensHash` in the sync manifest, format versions in the sync hello and the backup header, explicit store recreation. A peer that closes the connection without answering our hello is shown as refused.
- 2026-12-18: no compatibility between development builds at all before the release: an incompatible change raises the format version and the store is recreated; no backfill or migration of earlier data. Compatibility code left from Phase 1 and earlier is removed.
- 2026-12-18: Phase 3 step 2: word timings record the audio they were made for (`tokensAudioHash`) besides their text identity; timings with either identity unknown count as absent. Sync protocol and backup format 3, store format 2. A note whose quote moved is re-anchored through the text edit; with several occurrences and no match there it stays unanchored. Reading without audio saves the place only for entries without audio; "Resume playback from here" is a later action.
- 2026-12-18: Phase 3 step 3: an EPUB imports from the Files picker (iOS) and by drag (Mac) as a folder of kind `book` with an imported manifest and one read-only document entry per spine item, in the order of "Import on disk" (staging, one save, rename; staging resolved only after the store opens). `BookDocument` resources carry an archive path instead of bytes; the app takes each out of the archive one at a time and checks its hash. The importer reads the copy the book keeps (`source.epub`), so the source descriptor describes exactly what was imported. Chapter IDs become entry IDs; resource IDs are already book-local and stay. A tap on a note reference opens a read-only sheet, also for a note in another chapter; a chapter whose document is missing, altered or unreadable shows an error and the others open. A folder with an imported manifest hides adding, removing, reordering and moving chapters, whatever its kind. Books are left out of sync and backup until step 5, with a notice on both screens. No format version raised: the store, documents, projection, sync protocol and backup format are unchanged.
- 2026-12-18: Phase 3 step 4: the book screen, `lastEntryID`, `continuousPlayback` on import, the `book` policy and `waiting` in the session, and conversion of a folder to a book and back (only `Folder.kind` changes). A book never skips a chapter whose audio fails to load: that is a failure the user sees. The test book keeps only the EPUB and short audio files in `DebugFixtures/TestBook/`; its word timings are built evenly at install time, so they are always current. No format version raised.
- 2026-12-18: `continuousPlayback` is on by default for every folder, books and collections (a plain `Bool`, default true; no `nil` state), not decided by `Folder.kind`. Supersedes Phase 1's decision 5 (off for every folder) and the step 4 idea of setting it at import. No migration and no version raised: the developer deletes the store. Step 4 review fixes: reading holds Resume only for playback in the same folder; a waiting session can be closed, releases the audio session and takes it again when audio arrives.
- 2026-12-18: before the release, format versions are not raised at all: a change to a model, sync or backup format changes it in place, with no migration, backfill, fallback or `nil`-as-default field; the developer deletes the store. Supersedes the earlier rule to raise a version for each incompatible change (AGENTS.md, the data model and Phase 3 steps updated).
- 2026-12-19: continuous reading of books ([books-continuous-reading.md](books-continuous-reading.md)): one text view holds all primary chapters of a book, with no setting and no second way to read one; the book text lives only in memory and every stored coordinate stays a chapter's own. Auxiliary chapters (`linear="no"`) stay out of the flow and open in a read-only sheet; they are not spoken. Following playback is a state (following or free reading), not a timeout; choosing a place never moves the audio; Previous and Next in the player follow the session. No format version raised.
- 2026-12-19: a book has one reading place (chapter, offset, text identity, one date) in place of `lastEntryID` and the chapters' own positions; reading writes only it, a chapter's position stays the audio's; Play in a freely read reader starts at the reading place; progress is that place in the book. A book is always an imported document: conversion between folder and book is removed.
- 2026-12-19: a book's audio gets a screen of its own (decision 12): chapter states, generation of several chapters, freeing audio, and alignment with the user's files, a file picked for each chapter, never matched automatically. Phase 4 splits into 4a (queue and that screen, in the MVP) and 4b (speaking on the fly in chunks, after the MVP, after measuring speech without the GPU). Book alignment moves from Phase 6 to 4a; a design document for Phase 4 is written when the phase starts.
- 2026-12-19: after review of decision 12: a chapter's source is the book's speech settings or a file chosen for it, with no per-chapter voice in the MVP; a book takes the global speech settings at import and keeps them (closes "One voice per book"); a chapter's source, its current audio (recorded with what made it), its queue job and its local file are independent; queue rules for files, priority and duplicates; chosen files are copied when chosen and only generated audio can be freed; jobs and chosen files stay local. 4b may schedule work apart from the 4a queue.
- 2026-12-19: no backup choice for generated audio: a chapter has one current audio or none, generated or the user's, and it syncs and is backed up always, with its word timings, as the audio of other entries is today. The choice was added in the review of 2026-12-17 (40db741) with no stated need. Freeing audio on a device stays in Phase 4a, to be reviewed on its own.
- 2026-12-19: Phase 3 step 5: books sync and are backed up; `BookExclusion` and its notices are gone. A book arrives whole or not at all (a staged `PendingBook`, one save in a context of its own); documents, resources and the book's data travel by hash; the source file never syncs; audio and word timings go as for ordinary entries. A deletion from a peer runs first in the merge, on a context with nothing else pending, and `DeletionService.delete` saves what is pending before it deletes a book. No format version raised. Not checked on a device.
- 2026-12-19: Phase 4a design accepted ([books-speech.md](books-speech.md)) after three reviews: a local SwiftData queue, one speech job at a time in the whole app (`SpeechWork`), priorities that follow the chapter the session waits at, generation ahead of the two next chapters without audio only, the book's voice and speed on `Folder`, the audio's origin and the chapter's source on `Entry`, chosen files stored apart from jobs, every job checked before it starts against the audio it was queued for, and the fetch of a file decided apart from which record is newer.
- 2026-12-21: Phase 4b: speech on the fly keeps nothing. Play in a chapter without a file here speaks it from the chosen place, through the existing synthesis and playback session; the place is saved as text only. Lasting audio comes only from the generate commands; 4a's generate-ahead (decision 5 of books-speech.md) is removed, and Play no longer queues generation. Supersedes the 2026-12-20 draft that turned every stream into the chapter's audio.
- 2026-12-22: installed audio always has word timings of its text and of itself; audio without them is refused at every source (generation, ZIP, sync, restore, text edits), and playback has no rules for untimed audio. A recording of the user survives text edits and syncs with the words that are left, and is deleted or replaced only with the user's consent, which syncs and is backed up as `deletedRecordings`. See [books-playback.md](books-playback.md#audio-always-has-timings).
