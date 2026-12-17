# Book support plan

Status: **planning** (written and revised 2026-12-17). Nothing below is implemented yet.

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
- Generate the following chapters ahead.
- Continue on another device, including listening on iPhone to a book generated on Mac.

After the MVP: images, tables, footnotes, full typography, re-conversion, other formats.

Non-goals for now: DRM-protected books, publisher-accurate layout, rendering the source file directly, editing books.

## Decisions

1. **Convert on import.** Books become Koro's own text format. Source files are not rendered at read time.
2. **A book is a `Folder` marked as a book; a chapter is an `Entry`.** A folder such as a podcast collection stays one item on the home screen, and so does a book.
3. **Structure lives beside the text.** `Entry.body` stays inline Markdown.
4. **Structure, contents and source references are saved from the first import**, even though the reader and speech use them later. Otherwise every book would need re-conversion.
5. **The position in a book is a text position.** Audio time is an optimization on top of it.
6. **Continuing to the next entry is a folder setting**, on by default for books and off for other folders.
7. **Keep the source file** and record the converter version. Automatic re-conversion comes after the MVP.

## Invariants

Breaking any of these loses user data or desynchronizes highlighting.

- Word timings (`WordToken.nsRange`), notes and block ranges use UTF-16 offsets in the *rendered* body, as returned by `MarkdownTextHelper.cleanText`.
- Existing libraries open unchanged. New model properties are optional or have defaults.
- A missing key from an older peer or backup means "keep the local value". Clearing a value is sent explicitly and is distinguishable from a missing key.
- An older version of the app must still show a synced or restored chapter as readable text.
- Characters from a source book that look like Markdown (`*`, `_`, `[`, `` ` ``, `\`) are escaped on import.
- Freeing space on one device never removes audio on another.
- Derived data never prevents opening a chapter. If structure does not match `renderedTextHash`, or a range is invalid, show the inline Markdown. Stale word timings turn highlighting off. Damaged or missing contents fall back to the plain chapter list.
- Test migrations and restores on a copy of a real library.

## Data model

Names are proposals.

`Folder` (new fields):

| Field | Meaning |
|---|---|
| `kind` | collection (default) or book |
| `author`, `language` | book metadata |
| `continuousPlayback` | play the next entry when one ends |
| `lastEntryID`, `lastEntryUpdatedAt` | which chapter to resume |
| `contents` | tree of contents; leaves point to an `Entry` and optionally an offset in it |
| `sourceDocumentID`, `sourceFormat`, `sourceHash`, `converterVersion` | provenance |

`Entry` (new fields):

| Field | Meaning |
|---|---|
| `structure` | encoded ranges, see below |
| `sourceRefs` | source href and fragment ranges; one chapter may have several |
| `textOffset` | current reading position, with its own update date |
| `lastPositionAudioHash` | which audio `lastPosition` belongs to |
| `finishedAt` | the chapter was played or read to the end |

### Position and progress

- `textOffset` is the main position. `lastPosition` (seconds) is used only when `lastPositionAudioHash` matches the current audio; if it differs or is missing (an older peer), then the time is found from the word timings nearest to `textOffset`.
- Without audio, the chapter opens as text at that place.
- Opening or rewinding a finished chapter does not clear `finishedAt`. Only an explicit action does.
- Book progress is weighted by rendered text length, not by chapter count.
- A furthest-reached position is deferred.

### Reading and listening at once

The user can listen to one chapter while reading another. No second saved position is needed:

- Playback updates `lastEntryID`. Reading updates it only when nothing is playing.
- In the playing chapter, `textOffset` follows the audio.
- Another open chapter remembers its own `textOffset` and does not affect "Resume".

Example: listening to chapter 10, rereading chapter 3 while playback moves to 11. "Resume" opens chapter 11.

### Order and contents

- `sortOrder` defines the playback order. `contents` defines navigation.
- Imported books are protected from reordering and removing single chapters. Deleting the whole book is allowed.
- An older version can still reorder or remove chapters. Skip contents leaves that point to a missing entry; the chapter list by `sortOrder` always works.

### Structure

Versioned, and tied to the rendered text it was made for. Three categories:

| Category | Examples |
|---|---|
| Blocks | paragraph, heading, verse, code |
| Containers | quote, list, list item, section |
| Inline | footnote reference, link, image, language, unspoken |

The Phase 2 format specification must state how ranges may nest and overlap, their order, and what happens to unknown types (treated as plain text). Implement only what a phase needs.

### Hashes

Keep these distinct. Add each when something first needs it.

| Hash | Answers |
|---|---|
| `bodyHash` (exists) | did the Markdown source change |
| `renderedTextHash` | are the text ranges still valid |
| `structureHash` | did the structure change |
| `speechInputHash` | is the generated audio still current: text, structure as it affects speech, voice, speed, engine |

The same visible text can need new audio, for example when headings gain pauses or footnote markers stop being spoken.

`speechInputHash` arrives in Phase 4 with text, voice, speed, engine and model version. Phase 5 adds the structure that affects speech. A running generation whose input changed is discarded.

## Data policy

| Data | Policy |
|---|---|
| Text, structure, contents | permanent, synced |
| Notes, position | permanent, synced |
| Source file | kept for recovery and re-conversion; syncing it is an open question |
| Imported audiobook | user data, synced |
| Generated audio | reproducible; can be transferred between devices and freed locally |
| Word timings | tied to one version of the audio and text |

Proposal for Phase 0: freeing space is local state. It does not bump the entry version or send a tombstone, and the audio is not fetched again unless the user asks.

## Import architecture

A new package, `Packages/BookImport`, with no SwiftData or UI dependency:

```
source file → importer (per format) → BookDocument → serializer (shared) → body + structure + contents + source refs
```

- `BookDocument` is format-neutral: metadata, cover, contents, chapters, typed blocks and inline elements, assets.
- An importer only produces `BookDocument`. It never computes offsets or writes Markdown.
- The serializer is the only place that escapes Markdown and computes UTF-16 ranges. Its tests assert that `MarkdownTextHelper.cleanText` of each body equals the expected plain text.
- The app turns the output into a `Folder` and its entries, all or nothing.

### EPUB rules

Read with `ZIPFoundation` (already an app dependency): `container.xml` → OPF → XHTML.

- **The spine defines the reading order and the content.** The contents (`nav` or NCX) define navigation and chapter boundaries. Text outside the contents is never dropped.
- Define and test: no contents; `linear="no"`; several anchors in one file; text before the first contents link; nested contents; missing or repeated anchors; a chapter with only an image; non-breaking spaces and soft hyphens; hidden text.
- Encrypted fonts alone do not make a book DRM-protected. Report DRM only when the text cannot be read.
- Imported files are untrusted: reject paths that leave the extraction folder and bound the unpacked size.

## Phases

```
Phase 0 (research and design) runs alongside phases 1 and 2.
Phase 1 (continuous playback) ─┐
Phase 2 (book import) ─────────┴→ Phase 3 (books in library) → Phase 4 (speech) → 5 → 6
```

Phase 0 does not block phases 1 or 2. Its results are needed by Phase 3 (position, audio policy) and Phase 4 (measurements).

### Phase 0: Risks and design

Time-boxed.

- [ ] On a physical iPhone, measure for Kokoro and Phonon: time to first sound, generation speed against playback speed, memory on a long chapter, audio size per hour.
- [ ] Open a very long chapter in the reader and check load time and scrolling.
- [ ] From the measurements, decide whether chapters need technical audio segments. A single-chapter book or one without contents is the hard case.
- [ ] Settle the position model and the audio policy above.

Save the measurements in `experiments/books/`, as `experiments/swift-espeak-dtw/BENCHMARKS.md` does. Include one run of about 20 minutes per engine, to see speed after the phone warms up, and temporary disk space.

Done when: the measurements are saved and the decisions are in the log.

### Phase 1: Continuous playback in folders

Useful on its own for existing folders, such as podcasts.

- [ ] Move playback ownership out of the reader screen. `PlaybackViewModel` is bound to one `Entry` and pauses when released.
- [ ] Apply the "Reading and listening at once" rules.
- [ ] Define session states: idle, preparing, playing, paused, waiting for generation, failed, finished.
- [ ] Advance by `sortOrder`. A collection may skip entries without audio; a book never skips silently.
- [ ] Define what happens when the user opens another entry or folder, audio is removed, the order changes, or the last entry ends. The reader must not jump away while the user is reading elsewhere.
- [ ] Add `continuousPlayback` and `finishedAt`. Today the position returns to zero at the end, so a finished entry looks unstarted.
- [ ] Save the position during playback, not only on leaving the reader or going to the background.
- [ ] Previous and next in the app and in system playback controls.
- [ ] Sync and backup for the new fields.

Done when: a folder plays through on a locked iPhone, and resumes correctly after the app is killed.

### Phase 2: Book import

- [ ] Specify `BookDocument`, structure, contents and source references.
- [ ] Serializer and tests (escaping, surrogate pairs, combining characters, right-to-left text).
- [ ] EPUB importer with small fixtures.
- [ ] Try several real books early and record what broke.

Done when: on the control books, no text is lost or duplicated compared with the spine, and the chapter order is right.

### Phase 3: Books in the library

- [ ] New `Folder` and `Entry` fields.
- [ ] Import flow with progress, cancel and clear errors; atomic; keeps the source file.
- [ ] Book screen: cover, author, contents, resume, progress.
- [ ] Text position: saved while reading, restored with and without audio.
- [ ] Turn an existing folder into a book and back.
- [ ] Protect imported books from structural edits; fall back to the chapter list when contents are unusable.
- [ ] Make book fields converge after sync through an older peer, even when folder and entry versions match.
- [ ] Sync and backup; deleting a book removes its source file.

Done when: a book can be read across weeks and two devices without losing the position.

### Phase 4: Speech generation and audio

The largest risk. Design it separately, using the Phase 0 results.

- [ ] Persistent queue that survives relaunch and retries only what failed.
- [ ] `speechInputHash`: stored with generated audio; outdated audio is marked, not deleted.
- [ ] Start listening from a chosen place, generating it if needed.
- [ ] Generate ahead of the listening position, not the whole book.
- [ ] Decide what runs in the background on iOS.
- [ ] Failures: generation error, not enough space.
- [ ] Storage view and freeing audio locally; transfer of generated audio between devices.
- [ ] Check audio file naming. `TTSService` names files after `persistentModelID.hashValue`, which appears to differ between launches and may leave orphaned files.

Done when: listening on an iPhone moves through chapters without waiting, or the wait is shown clearly, and a book generated on Mac plays on iPhone.

### Phase 5: Presentation and pronunciation

- [ ] Reader styles for headings, quotes, lists, verse and code, on iOS and macOS.
- [ ] Speech uses the structure: pauses and unspoken ranges, with mapping from spoken text back to displayed offsets.
- [ ] Add the structure that affects speech to `speechInputHash`.

Done when: a heading and a quote look and sound distinct, and highlighting stays aligned.

### Phase 6: Rich content

- [ ] Images, footnotes, internal links, tables (readable fallback first).
- [ ] Search within a book.
- [ ] Re-conversion that carries over notes and positions, including split or merged chapters. Needs its own design.
- [ ] More importers (candidates: FB2, HTML articles, long plain text, DOCX).
- [ ] EPUB with an existing audiobook through the current alignment pipeline; EPUB 3 media overlays.

## Sync and backup

The existing mechanism stays. Each kind of data gets its own conflict rule.

- Content and metadata follow `version` and `updatedAt`, as now.
- Position merges by its own date, as `lastPosition` does, and never bumps the book or entry version.
- Structure and contents travel with a hash, as tokens do.
- Audio availability is per device.
- Manifest fields are optional. `SyncEngine.applyFolderRecord` and `applyEntryMetadata` keep local values when a key is absent.
- Known gap: a new device that receives a book through an older peer gets a plain folder with the same version, so it never converges with the original. Fixed in Phase 3: either a separate hash for book metadata, or filling absent fields from the peer that has them. Values cleared on purpose must not come back.
- Backup items are dictionaries, so new keys are additive.

### Existing bug, to fix independently of books

`BackupManager` saves `lastPosition` without `lastPositionUpdatedAt`, so a restored position can lose to an older one on the next sync. Restore also applies the position only when the entry record itself is newer than the local one. Fix both and test restoring over an existing library.

## Open questions

- What kinds of books matter most? Technical books make code, tables and formulas more urgent.
- Read-only books, or can a chapter's text be edited to fix conversion errors?
- XHTML parsing: `XMLParser` alone, or add a tolerant HTML parser for broken books?
- One voice per book, or the global setting?
- Sync source files between devices?

## Decision log

- 2026-12-17: initial decisions (convert on import, folder as book).
- 2026-12-17: after review: structure from first import, text position, MVP boundary, spine order, phase dependencies.
- 2026-12-17: playback wins over reading for resume; imported books are structurally read-only; `speechInputHash` moves to Phase 4.
