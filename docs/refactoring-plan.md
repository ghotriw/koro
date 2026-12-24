# Refactoring plan

**This file is temporary.** It lives only on the `refactoring` branch. When every step below is done:

1. Move the rules that must outlast the refactoring to `AGENTS.md` or the permanent documents in `docs/`.
2. Delete this file.
3. Merge `refactoring` into `main`.

The plan comes from an architecture review of `main` at `3612631` (23 December 2026). The review read the code; it did not
run the tests or a profiler. The plan was then reviewed and corrected. The bugs named here were found by reading; only the
one of the restore (step 2) has been reproduced by a test.

## Rules

- Steps go in order, unless a step says otherwise. Each leaves the app working and can be reviewed on its own.
- A step that moves code does not change behavior. A behavior change is a separate commit, with a test.
- Playback changes are minimal: no new controls or rules on the way.
- Formats can change directly until the first public release with books: no version bumps, migrations or fallbacks (see
  `AGENTS.md`).
- Before a step is ticked, the app tests and the tests of the packages it touched pass. Device checks that were not made
  are written down under the step.
- What turns out wrong in this plan is corrected here, in the same commit as the code.

## Progress

- [x] 1. Tests on every push
- [x] 2. Safe library writes
- [x] 3. Small fixes in sync and import
- [x] 4. One description of a record for sync and backup
- [x] 5. An explicit sync merge session
- [x] 6. A smaller `PlaybackSession`
- [x] 7. Local cleanups
- [x] 8. A library package

## 1. Tests on every push

First, so that it guards the steps after it.

**Problem.** The only workflow, `release.yml`, runs for a version tag or by hand. A regression shows at the release.

**Change.** Move the test job to a reusable workflow, called by `release.yml` and by a new one for pushes and pull
requests. The `xcode-27` runner is hosted by GitHub (checked on 23 December 2026), so pull requests from forks may
run on it.

**Done when** a push to a branch runs the package tests and the app tests, and a release still depends on them.

## 2. Safe library writes

**Problem.** Sync and generation save the store first and delete replaced files after. Screens do not:

| Action | Where | Now |
| --- | --- | --- |
| Delete an entry | `FolderView.deleteEntry` | file deleted at once, no explicit save |
| Delete an ordinary folder | `DeletionService.delete(_: Folder)` | files deleted at once, no explicit save |
| Change or remove a cover | `LibraryView`, the folder editor's callback | old image deleted at once, no explicit save |
| Edit a text | `EntryView.save` | audio can be deleted before `try? save()` |
| Create an entry | `BookCreationView.startCreation` | the view inserts, saves, and cleans up after a failure itself |
| Add, edit or delete a note | `ReaderView`, `BookReaderView`, `NotesView` | no explicit save |
| Create a folder, import a chapter archive | `LibraryView.addFolder`, `FolderView.importZip` | no explicit save |
| Reorder, mark unfinished, set the book's voice, free or fetch audio | `LibraryView`, `FolderView`, `BookAudioView`, `BookAudio` | `try? save()` |

A crash or a failed save can leave a record that names a deleted file, or lose a change the user was told was made.

**Restore has a hole too.** `restoreBackup` changes many records and then saves once. When it reaches the entry that plays,
`AudioLibrary` posts `WillChange`, and `PlaybackSession.savePosition` saves the shared context: a half-restored library is
stored. If the restore then fails, its rollback cannot undo that, and it deletes audio files the stored records name.
`Change` is also posted before the last save, so the player can load a file that a rollback removes.

### The transaction

Add one type for changes to the library. Every command runs these steps on the main actor, without an `await` between them:

1. **The player stores its place**, while the old audio and timings are still there.
2. **Save what was pending.** If this fails, stop and throw. No rollback: it would discard changes that are not the command's.
3. **Change the records**, and put new files beside the old ones. Nothing else may save the context until step 4.
4. **Save.** If this or step 3 fails, roll back, remove the files the command brought in, and throw.
5. **Delete the replaced files**, and only then post `Change`.

### Files

- Until step 4 has succeeded, the bytes of the old file stay where the store says they are. Deferring the deletion is not
  enough when a new file takes the old one's path.
- So a new file always gets a unique name, and `AudioLibrary.install` refuses a destination that exists instead of calling
  `replaceItemAt`. A name made from a part of the hash is not unique: `TTSService.audioFileName` uses 8 hex digits.
  `LibraryFiles` must still recognize the names when the library is erased.
- The defaults of `discard` that delete at once go away, so that a caller cannot forget. `AudioLibrary.free` also deletes its
  file only after the save.

### Order of work

- [x] Write a failing test for the restore, then make `WillChange` and `Change` follow the transaction, and move restore to
      it. Done: `LibraryTransaction`; a new name for generated audio every time; the whole hash in the name of received
      audio, so that a sync takes over the file an unsaved one left.
- [x] Move the actions that change files: deletion, covers and folder properties, text edits, new entries, generation,
      alignment, chapter archives, freed audio and the files chosen for chapters. Done: `LibraryCommands` and
      `DeletionService`. `AudioLibrary` takes a transaction; only a sync still passes `discard` and `commit`, until step 5:
      it saves record by record and rolls nothing back. A cover whose hash cannot be computed is an error.
- [x] Move the rest: notes, order, marking as unfinished, the book's voice, asking for freed audio. Success messages come
      after the save. Done: `LibraryCommands`, `DeletionService` and `BookAudioCommands`; the screens show the errors.

**Take care.** A rollback of objects that were not loaded traps in SwiftData: load what the deletion cascades to first, as
`DeletionService` does for books.

**Done when** no view calls `modelContext.save()`, `insert` or `delete`, and tests show:

- When the first save fails, changes pending from elsewhere are still in the context.
- When the second fails, the records are as before, the old file has the same contents, and no new file is left. This holds
  for deletion, covers, text edits, notes and new entries.
- When it fails for the entry the player holds, by an edit or by freeing its audio, the player keeps its place and state and
  hears of no change.
- A restore that fails while an entry plays leaves the library and its files as they were.

## 3. Small fixes in sync and import

**Problem and change.**

- `SyncEngine.flushIfComplete` reads the entry with `try? fetch`, so a failed read counts as "no such entry" and an insert
  goes on. Make a failed read hold the record back and reach `throwFailure`. `applyBookIfComplete`
  does the same for a whole book. Check the other `try? fetch` calls of `SyncEngine` too.
- `FolderView.importZip` unzips on the main actor. Unzip and check the archive off it; only the change to the library
  stays there. Run it through `LibraryActivity`, since it then suspends and erasing the library must wait for it.
  The folder can be deleted meanwhile (`keepsInLibrary` holds off a sync only while its screen is open), so the work gets
  the folder's id. Back on the main actor, fetch the folder again, check that it still takes imports and that the task is
  not cancelled, and only then run the command of step 2.
- `SyncEngine` hashes received audio on the main actor, though `SyncFolder.fetchObject` has just checked the same file.
  Check it once, off the main actor, and keep the check that the hash is the one the record names.

**Measure, then decide.** With a long book on a Mac, a sync without changes took 134 ms, of which the merge 72 ms and one
manifest build 39 ms, both on the main actor (`experiments/books/MEASUREMENTS.md`). Measure it on an iPhone before changing
it, as [the guide](../experiments/books/LongBookBench/IPHONE.md) says.

Decided on 2026-12-23: nothing changes. On an iPhone with 425 entries the merge took 56 ms and the two builds 36 to 46 ms
each, about 160 ms in a row. That is short enough for work that runs once per sync. It grows with the number of entries,
so measure again if a library of several long books feels slow.

**Done when** neither unzipping nor hashing audio runs on the main actor, and tests cover a failed read during the apply
and a folder deleted while its archive is prepared.

## 4. One description of a record for sync and backup

**Problem.** Sync describes folders, entries and notes with the `Codable` types of `SyncManifest`. Backup writes the same
fields by hand into `[String: Any]`. A new field of `Entry` touches 5 to 7 files, and a forgotten one is not a compile
error: it is lost in a sync or a restore. Shared types alone do not cure that: a field can be missing from them too.

**Change.**

- Make shared `Codable` records for a folder, an entry and a note, each with one mapping from the model.
- Sync and backup wrap them and add only their own fields, such as `audioIsShared` or the names of files in the archive.
- Restore decodes the types and refuses a manifest that cannot be decoded, before anything changes.
- **A test classifies every field.** It goes through the attributes of the SwiftData schema and fails for one that is not
  listed as synced, backed up, both, or local to the device. It comes first, against the code as it is now.
- **Merge rules stay separate.** Sync compares versions; a restore is the user's deliberate act and compares dates.
- **The checks stay**: the versions, before anything changes; hashes, timings, file names and plausible record versions. A
  manifest that decodes is not yet a valid one.
- A backup is not newer than the records it was made from. Dates were rounded in a backup; the shared records keep them
  exactly, so the comparison that allowed for it is gone.
- Split `restoreBackup` into reading, checking, staging and merging.

**Done when** all of these hold:

- `BackupManager` has no `[String: Any]`.
- The field test passes, and a round trip of every classified field through sync and backup keeps its value.
- Restore is tested for an entry whose audio is not in the backup, for the user's own recordings, and for records deleted
  here.

## 5. An explicit sync merge session

**Problem.** `SyncEngine` is a static `enum` whose state is in a `@TaskLocal` session. Resources are strings such as
`audio:<id>`, and a failure to save is left aside for `throwFailure`. `flushIfComplete` is about 240 lines long.

**First, tests for what an error stops.** With ordinary `throws` it is easy to make one bad record fail the whole sync:

| Error | Effect |
| --- | --- |
| What arrived for a record is damaged or does not fit | that record, or its whole book, is left as it is; the sync goes on |
| A resource is not available now | the sync goes on without it, and the next one asks again |
| The library here cannot be read or saved | the sync fails and publishes nothing |

Some of this is tested already; fill the gaps. Test also that an error or a cancellation removes the staged files, and that
the list of replaced files is then **dropped, not carried out**: the store can still name them.

**Change.**

- Turn the session into an object made by `FolderMerge` for one run, with the context and `BookStorage` it works on.
- Replace the names with an `enum` of resources, and `throwFailure` with ordinary `throws`.
- Split `flushIfComplete`: decide what to apply, prepare the files, apply.
- Put books, entries, notes and covers in files of their own.

**Done when** `SyncEngine` has no static state, including the test hooks, and the sync tests pass with the same
expectations.

## 6. A smaller `PlaybackSession`

**Problem.** One type of about 2100 lines holds the player, live speech, the reading position, moving between chapters,
preparing the next one, the audio session and Now Playing.

**Change.** Not a rewrite. Take out, one commit each, the parts with the fewest ties:

1. Now Playing: what is published and when. Done: `NowPlayingPublisher`.
2. The audio session, its interruptions and route changes. Done: `PlaybackAudioSession`.
3. The preparation of the next chapter. Done: `NextChapterPreparation`.

The preparation has one owner, which cancels it. A result is applied only if the session still wants that chapter with that
audio. Before moving it, find which of these `BookSpeechPlaybackTests` does not cover yet, and add them: moving to another
chapter, replaced audio, and stopping, each while the next chapter is being prepared.

The session stays the only owner of the state and the position. Pass in the sync obstacle and the synthesizer instead of
reaching for `FolderSyncController.shared` and `TTSService.shared` (done). Then look again whether more is worth taking out.

**Decided.** The refactoring of the session ends here. Live speech, the reading place and the moves between chapters all
change the same state and position; taking them out only to make the class smaller would add ties. Come back to it when a
concrete problem asks for it.

A failed read of the held entry is no longer taken for its deletion: the session still stops, since it can neither save
the place nor show the entry, but the entry stays the last one played.

**Done when** the three parts are types of their own and the existing playback tests pass unchanged. On a device: seeking, word
highlighting, an interruption, the lock screen controls and the move to the next chapter. All done;
checked on an iPhone.

## 7. Local cleanups

Independent of each other; any can go earlier when its code is touched anyway.

- Done: `TTSService` only makes audio. Loading the engines (`SpeechEngines`), Kokoro's text and rendering (`KokoroText`,
  `KokoroEngine`) and installing (`StagedSpeech`) are types of their own.
- Done: `ReaderView` and `BookReaderView` share adding a note, opening a note reference and exporting a chapter
  (`ReaderActions`).
- Done: the audio, covers, books and chosen files' directories come from `LibraryFiles`; no other file works out
  Documents.
- Done: an entry stores the name of its audio file (`audioFileName`), and `audioFileURL` works out where it is now.
- Done: `FileHashing.backfillHashes` is removed. Every path that sets audio, a cover or a text sets its hash in the same
  save.

**Done when** each item is done or struck out here with the reason.

Checked on an iPhone: making audio with Kokoro and with Phonon, live speech, switching the engine in the audio settings;
adding a note, opening a note reference and sharing a chapter in both readers.

## 8. A library package

**Problem.** Models, sync, playback and screens are one target. Nothing stops a wrong dependency, services are reached
through `shared` where nobody sees it, and `test/Reader` and the benchmarks take the sources through symbolic links.

The number of `shared` objects is not the measure. The aim is that dependencies are visible and the library can be tested
without the app.

**Change.** Make `Packages/KoroLibrary` with the models, files, library commands, sync and backup. Each part below builds
and passes the tests on its own.

- [x] Set the boundary and the direction of the dependencies.
- [x] Free the library code of screens, playback, speech engines and global services; `KoroApp` makes and passes them.
- [x] Move the models and the file operations. Done: `Packages/KoroLibrary`; `BookSync` became `BookData`. A store made
      by the build before opens as it is. The package has no tests of its own yet: `KoroTests` imports it `@testable`.
- [x] Move the library commands.
- [x] Move sync and backup. `public` was then set anew from the compiler's errors, by name: a few members
      that share a name with a used one are open too.
- [x] Move the tests and benchmarks to the package, without symbolic links to library code, and add it to CI. Done: 382
      tests run without the app. `LibraryCommandsTests` and `AudioFreeingTests` stay in `KoroTests`, since they also run
      the commands of the audio screen and the queue. Of `LongBookBench` only links to the reader's files are left.
      `test/Reader` is gone: its 13 tests are in `KoroTests`, which tests the text views anyway.

### The boundary

Found by compiling the files outside the app, as a package with stubs for what they lack; it builds for macOS and iOS.
Each layer with only those above it builds too (macOS).

`KoroLibrary` depends on `BookImport`, ZIPFoundation and the system. It knows nothing of `KoroModels`, the engines,
playback, `SpeechAlignment` or SwiftUI. The app depends on it, never the other way. It is one module, filled in layers;
the compiler does not hold the layers apart, so a file must not use a layer below its own in this table.

| Layer | Files |
| --- | --- |
| Models and files | `Models`, `AudioOrigin`, `AudioJob`, `LibraryStore`, `LibraryTransaction`, `AudioLibrary`, `SpeechChoice`, `WordToken+Remapping`, `CoverImageManager`, `BookStorage`, `BookData`, `BookProtection`, `ChapterReading`, `EntryProjection`, `TextProjectionSupport`, `NoteAnchoring`, `ReadingPosition`, `FormatVersions`, `FileHashing`, `FileSnapshot`, `BooksPerf` |
| Commands | `LibraryCommands`, `DeletionService`, `StagedSpeech`, `BookImportService`, `ChapterArchive`, `ImportArchive`, `LibraryActivity` |
| Sync and backup | `LibraryRecords`, `SyncEngine`, `SyncManifest`, `Backup*`, and `Sync/` without `FolderSyncSection` |

These stay in the app, though they are near: the text of a book for the reader (`BookText`, `BookReadingRules`,
`BookScreen`, `ImageDisplay`, `ReaderBlockStyle`, `EntryPresentation`), the choice of the next entry to play
(`NextEntry`), the queue and the running of speech work (`AudioQueue`, `SpeechWork`), the audio screen's commands
(`BookAudio`), `BookImportController` and `DebugTestBook`.

The app uses the library through `public`, written type by type as the files move. No `@testable` or shared package name
in place of it: they would hide the boundary again.

### What to free first

Everything the library took from the app when the boundary was set:

- Done: `DeletionService` deletes an entry's job and chosen file itself, and posts `AudioLibrary.EntryDeleted`, at which
  the queue stops its work.
- Done: `CurrentAudio` is in `AudioLibrary`; `SpeechEngineKind`, `SpeechPriority` and what `RememberedSpeech` stores are in
  `SpeechChoice`; the version of an engine's model stays in the app (`ModelStore+Shared`), and the library takes it as a
  parameter.
- Done: `WordToken.remapped` has a file of its own, `NSRange.fits` is in `TextProjectionSupport`, and `PlatformImage` in
  `CoverImageManager`. The benchmark needs no stubs any more.
- Done: `KoroApp` makes the sync controller, `ItemsInUse` and `LibraryActivity` and passes them; the merges get what is in
  use from the controller, the screens take all three from the environment. The view modifier is in `KeepsInLibrary`.
- Done: `LibraryLauncher` translates the `ScenePhase` for `AutomaticSync`, which does not import SwiftUI.
- Done: neither `LibraryFiles` nor `LibraryStore` has a default place. In the app's tests the default was the sandbox, but
  a package's tests have none, and the library deletes files there. `KoroApp` calls `LibraryFiles.use` before the store
  opens, tests of the package set a temporary place, and `LibraryFiles.current` stops the process when it is unset.

The files of the table now build outside the app without a stub, for macOS and iOS.

`shared` stays where nothing is reached behind anyone's back: the caches of texts and documents, the covers, which only
follow `LibraryFiles`, and the sync log, which nothing reads but its screen.

**Done when** the package builds and tests on its own and in CI, and the app target has no model, sync or backup code.
