# Book support plan

Status: **Phase 0 done** (2026-12-17). Phases 1 and 2 are next.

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
- Generate the following chapters ahead while the app is active.
- Continue on another device, including listening on iPhone to a book generated on Mac.

After the MVP: background generation, images, tables, footnotes, full typography, re-conversion, other formats.

Non-goals for now: DRM-protected books, publisher-accurate layout, rendering the source file directly, editing books.

## Decisions

1. **Convert on import.** Books become Koro's own text format. Source files are not rendered at read time.
2. **A book is a `Folder` marked as a book; a chapter is an `Entry`.** A folder such as a podcast collection stays one item on the home screen, and so does a book.
3. **Structure lives beside the text.** `Entry.body` stays inline Markdown.
4. **Structure, contents and source references are saved from the first import**, even though the reader and speech use them later. Otherwise every book would need re-conversion.
5. **The position in a book is a text position.** Audio time is an optimization on top of it.
6. **Continuing to the next entry is a folder setting**, on by default for books and off for other folders.
7. **Keep the source file** and record the converter version. Automatic re-conversion comes after the MVP.
8. **No background generation in the MVP.** Generation runs while the app is active. On a locked iPhone, playback stops at a chapter that is not generated yet and shows that it is waiting.

## Invariants

Breaking any of these loses user data or desynchronizes highlighting.

- Word timings (`WordToken.nsRange`), notes and block ranges use UTF-16 offsets in the *rendered* body, as returned by `MarkdownTextHelper.cleanText`.
- Existing libraries open unchanged. New model properties are optional or have defaults.
- A missing key from an older peer or backup means "keep the local value". Clearing a value is sent explicitly and is distinguishable from a missing key.
- An older version of the app must still show a synced or restored chapter as readable text.
- Characters from a source book that look like Markdown (`*`, `_`, `[`, `` ` ``, `\`) are escaped on import.
- Freeing space on one device never removes audio on another.
- A derived or converted value keeps the date of the user action it came from, never the time of the sync or calculation.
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
| `renderedTextLength` | UTF-16 length of the rendered body, for book progress without parsing every chapter |
| `tokensHash` | stored hash of `tokens`, so a sync does not load and hash every entry's word timings |
| `textOffset`, `textOffsetUpdatedAt` | current reading position and when the user set it |
| `lastPositionAudioHash` | which audio `lastPosition` belongs to |
| `finishedAt` | the chapter was played or read to the end |
| `localAudioState` | local only, never synced: see "Audio on each device" |

A book has hundreds of entries, and SwiftData loads a whole row when any of its properties is read. Therefore:

- Lists, the book screen and progress read only small fields (title, order, `renderedTextLength`, `finishedAt`), never `body`, `tokens` or `structure`.
- `structure` uses `.externalStorage` from the start. It is a new property, so this needs no migration.
- Word timings take about 1.1 MB per hour of audio (see the measurements), so a fully generated 60-hour book holds about 66 MB of them. Today `SyncManifest` hashes every entry's `tokens` on each sync; `tokensHash` replaces that, which also helps existing libraries. `tokens` keeps its current storage.

### Position and progress

`textOffset` is the main position. `lastPosition` (seconds) and its existing `lastPositionUpdatedAt` remain, because older peers keep sending them. The newer of the two positions wins:

| Situation | Result |
|---|---|
| Text position is newer | Use it. Seconds are found from the word timings nearest to `textOffset`. |
| Seconds are newer, their audio matches the local audio | Derive `textOffset` from the word timings. |
| Seconds are newer, their audio differs or is unknown | Keep the text position. Never apply seconds to other audio. |
| Only seconds exist (an entry from before books) | Keep the current behavior when the audio matches. |
| Seconds are newer, but there are no word timings | Keep both values. Derive the text position once timings arrive. |

"Audio matches" means `lastPositionAudioHash` equals the local `audioHash`. A record from an older peer has no `lastPositionAudioHash`; its `audioHash` is used instead when it matches the local one.

A derived position takes the date of the position it came from, so a derivation never beats a newer position from another device.

- Without audio, the chapter opens as text at that place.
- Opening or rewinding a finished chapter does not clear `finishedAt`. Only an explicit action does.
- Book progress is weighted by `renderedTextLength`, not by chapter count.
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

| Data | Sync | Backup |
|---|---|---|
| Text, structure, contents | always | always |
| Notes, position | always | always |
| Source file | open question | always |
| Imported audiobook | always | always |
| Generated audio | transferable; freed per device | the user chooses |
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
- Restoring a backup without generated audio sets `missing` for those chapters; their text and position stay.

Today `SyncEngine.stageOrApplyUpdate` fetches audio whenever hashes disagree and deletes local audio when an edited record has no hash and no size. Both paths must learn the states above before freeing space ships.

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

Phase 0 does not block phases 1 or 2. Its results are needed by Phase 3 (position, audio policy, storage) and Phase 4 (measurements and targets).

### Phase 0: Risks and design

Time-boxed. Measurements gather data; they have no pass thresholds.

Measurements are in [experiments/books/MEASUREMENTS.md](../experiments/books/MEASUREMENTS.md).

- [x] On an iPhone 14 Pro, with the app active: a 27-minute chapter generates in about 1 minute with Kokoro and with Phonon (about 27× playback speed), and takes about 29 MB per hour of audio. Peak memory does not depend on chapter length, because text is generated in chunks; throttling is known from earlier engine work.
- [x] A chapter of this length reads well in the reader.
- [x] One huge chapter ("Circe" from *Ulysses*, 4 h 14 min of audio): generated by Kokoro in about 12 minutes, one file and one token array work, the reader shows no slowdown. Technical audio segments are not needed in the MVP.
- [x] Temporary disk space: synthesis writes float PCM before encoding, about 350 MB per hour of audio (1.46 GB for "Circe").
- [x] Settle the position model and the audio policy above.

Out of scope: an earlier first sound. Today a chapter is generated whole before playback; changing that is a separate task.

Phase 4 targets, from these results: no wait between chapters while the app is active; a chapter without audio waits about as long as today's generation of that chapter, with progress shown.

A book of 200–300 chapters is not measured here: building one by hand is costly, and after Phase 3 an import creates it. The storage rules in "Data model" remove the expected risk, and Phase 3 checks them.

Done when: the position model and the audio policy are settled and in the log.

### Phase 1: Continuous playback in folders

Useful on its own for existing folders, such as podcasts.

Design: [books-playback.md](books-playback.md).

- [ ] Move playback ownership out of the reader screen. `PlaybackViewModel` is bound to one `Entry` and pauses when released.
- [ ] Apply the "Reading and listening at once" rules.
- [ ] Define session states: idle, preparing, playing, paused, waiting for generation, failed, finished.
- [ ] Advance by `sortOrder`. A collection may skip entries without audio; a book never skips silently.
- [ ] Define what happens when the user opens another entry or folder, audio is removed, the order changes, or the last entry ends. The reader must not jump away while the user is reading elsewhere.
- [ ] Add `continuousPlayback` and `finishedAt`. Today the position returns to zero at the end, so a finished entry looks unstarted.
- [ ] Save the position during playback, not only on leaving the reader or going to the background.
- [ ] Previous and next in the app and in system playback controls.
- [ ] Choose how new fields converge after passing through an older peer (see "Sync and backup"), and apply it to `continuousPlayback` and `finishedAt`.
- [ ] Sync and backup for the new fields. Test the migration on a copy of a real library.

Done when: a folder plays through on a locked iPhone when its audio exists, and resumes correctly after the app is killed.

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
- [ ] Text position: saved while reading, restored with and without audio, merged with seconds from older peers as in "Position and progress".
- [ ] Turn an existing folder into a book and back.
- [ ] Protect imported books from structural edits; fall back to the chapter list when contents are unusable.
- [ ] Apply the Phase 1 convergence rule to book fields, including when folder and entry versions match.
- [ ] Sync and backup; deleting a book removes its source file.
- [ ] Store `tokensHash` and use it in the sync manifest; fill it for existing entries on first use.
- [ ] Test migrations from the current release and from Phase 1, on a copy of a real library.

Done when: a book can be read across weeks and two devices without losing the position, and a book of 200–300 chapters opens, shows progress and syncs without visible delay.

### Phase 4: Speech generation and audio

The largest risk. Design it separately, using the Phase 0 results.

- [ ] Persistent queue that survives relaunch and retries only what failed.
- [ ] `speechInputHash`: stored with generated audio; outdated audio is marked, not deleted.
- [ ] Start listening from a chosen place, generating it if needed.
- [ ] Generate ahead of the listening position, not the whole book, while the app is active.
- [ ] In the background, finish or pause generation safely; on return, resume the queue. Playback waits at a chapter that is not ready and says so.
- [ ] Failures: generation error, not enough space. Check free space before starting a chapter, counting the temporary PCM file (about 350 MB per hour of audio).
- [ ] Progress covers the final M4A encoding too; today it stays at 99 % for about a minute on a four-hour chapter.
- [ ] `localAudioState` and the sync changes in "Audio on each device".
- [ ] Storage view and freeing audio locally; transfer of generated audio between devices.
- [ ] Backup option for generated audio.
- [ ] Check audio file naming. `TTSService` names files after `persistentModelID.hashValue`, which appears to differ between launches and may leave orphaned files.

Done when: with the app active, listening on an iPhone meets the Phase 0 targets for each engine, and a book generated on Mac plays on iPhone.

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

### Later: background generation

Not scheduled. Today the hybrid Metal generator is already disabled when the app is not active (`TTSService.appIsActive`, `KokoroPipeline.hybridGenerator`), but other models still load with `.cpuAndGPU`. Candidates: CPU and Neural Engine only in the background, or `BGContinuedProcessingTask` with background GPU access (iOS 26).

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

The existing mechanism stays. Each kind of data gets its own conflict rule.

- Content and metadata follow `version` and `updatedAt`, as now.
- Position merges by its own date, as `lastPosition` does, and never bumps the book or entry version. Text and audio positions combine as in "Position and progress".
- Structure and contents travel with a hash, as tokens do.
- Audio availability is per device; see "Audio on each device".
- Manifest fields are optional. `SyncEngine.applyFolderRecord` and `applyEntryMetadata` keep local values when a key is absent.
- Backup items are dictionaries, so new keys are additive.

### New fields through an older peer

A new device that receives a record through an older peer gets it without the new fields, at the same version, so it never converges with the original. This affects `continuousPlayback` and `finishedAt` in Phase 1 and every book field in Phase 3.

Phase 1 chooses one rule for all new fields: either a separate hash for the new fields, or filling absent fields from a peer that has them. Values cleared on purpose must not come back.

### Fixed: backup positions

Fixed 2026-12-17. Backups now save `lastPositionUpdatedAt`, and restore merges the position by its own date, whether or not the entry itself is restored. Seconds apply only to the audio they were measured in: backups save the entry's `audioHash`, restoring other audio drops the local position, and a backup position for other or not yet hashed audio is ignored. A backup without a position keeps the local one; a cleared position (a date without seconds) for the same audio keeps its date in an entry without a position, so an older one cannot return by sync. Backups made earlier count their position as of the entry's date, and only when the entry itself is restored.

## Open questions

- What kinds of books matter most? Technical books make code, tables and formulas more urgent.
- Imported books are structurally read-only. Can a chapter's text still be edited to fix conversion errors?
- XHTML parsing: `XMLParser` alone, or add a tolerant HTML parser for broken books?
- One voice per book, or the global setting?
- Sync source files between devices?

## Decision log

- 2026-12-17: initial decisions (convert on import, folder as book).
- 2026-12-17: after review: structure from first import, text position, MVP boundary, spine order, phase dependencies.
- 2026-12-17: playback wins over reading for resume; imported books are structurally read-only; `speechInputHash` moves to Phase 4.
- 2026-12-17: after second review: no background generation in the MVP; rules for combining text and audio positions; local audio states (available, missing, evicted); per-data backup policy; new-field convergence chosen in Phase 1; many-chapter performance measured in Phase 0; Phase 4 targets come from Phase 0.
- 2026-12-17: first Phase 0 measurement on iPhone 14 Pro: about 27× playback speed for both engines, about 29 MB per hour; ordinary chapters need no technical audio segments; an earlier first sound is out of scope.
- 2026-12-17: "Circe" measured (4 h 14 min of audio in about 12 minutes): no technical audio segments in the MVP; huge chapters wait for whole-chapter generation and need about 12× the audio size in temporary space.
- 2026-12-17: no separate many-chapter measurement in Phase 0; instead lists never read large fields, `structure` uses external storage, `tokensHash` is stored, and Phase 3 checks a 200–300 chapter book.
- 2026-12-17: Phase 0 closed: the position model and the audio policy are accepted as written. Backup positions fixed.
