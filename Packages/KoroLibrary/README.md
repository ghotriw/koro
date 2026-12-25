# KoroLibrary

The library of Koro: SwiftData models, the files of audio, covers and books, the commands that change them, the import
of books and chapters, sync and backup. The formats and rules are in [the book data
model](../../docs/books-data-model.md) and [the sync](../../docs/icloud-sync.md).

`swift test --package-path Packages/KoroLibrary` tests it without the app.

## Boundary

The package depends on `BookImport`, ZIPFoundation and the system. It knows nothing of screens, SwiftUI, playback,
speech engines and their models: the app depends on it, never the other way. What the library needs from the app is
passed in, such as the version of an engine's model. What the app must hear of is posted, such as
`AudioLibrary.EntryDeleted`, at which the queue stops its work.

- `KoroApp` makes `FolderSyncController`, `ItemsInUse` and `LibraryActivity` and passes them; screens take them from
  the environment. `shared` is only for what hides no dependency: caches, covers, the backup and the sync log.
- Make `public` only what the app uses. Do not reach into the package with `@testable` from the app.
- A public value type needs an explicit `Sendable`, and a public initializer if the app makes one.

It is one module in three layers, which the compiler does not hold apart. A file must not use a later layer:

1. Models and files: `Models`, `LibraryStore`, `LibraryTransaction`, `AudioLibrary`, `BookStorage`, positions,
   projections.
2. Commands: `LibraryCommands`, `DeletionService`, `StagedSpeech`, `BookImportService`, `ChapterArchive`,
   `LibraryActivity`.
3. Sync and backup: `LibraryRecords`, `Sync/`, `Backup/`.

## Changing the library

Screens never save, insert or delete by themselves. Every change is a command that runs in a `LibraryTransaction`, on
the main actor without an `await`:

1. The player stores its place, while the old audio and timings are still there.
2. What was pending is saved. If that fails, the command stops and rolls nothing back: the changes are not its own.
3. The records change, and new files are put beside the old ones. Nothing else may save the context.
4. The change is saved. If this or step 3 fails, it is rolled back and the new files are removed.
5. The replaced files are deleted, and only then the player hears of the change.

- **A new file always gets a name of its own.** Until the save, the store names the old file, so its bytes stay in
  place.
- **Load what a deletion cascades to** before changing anything: SwiftData traps when it rolls back objects that were
  not loaded.
- **A failed read is never "no such record".** Do not hide it with `try?` where something is inserted, deleted or
  dropped because of it.
- **Set a hash in the same save** as the audio, cover or text it is of. Nothing fills it in later.
- **After an `await`, fetch again by ID.** A sync can delete a record meanwhile. Long work runs through
  `LibraryActivity`, so that erasing the library waits for its end.
- A sync does not use the transaction: it saves record by record and rolls nothing back. The files it replaced are
  deleted after each save, and kept when it fails.

## Fields of a record

`LibraryRecords` describes a folder, an entry and a note once, for sync and backup. `CarriedFieldTests` goes through
the schema and fails for a field that is not listed as synced, backed up, both or local. Merge rules stay separate: a
sync compares versions, a restore is the user's deliberate act and compares dates.

## Where the files are

`LibraryFiles` is the only place that knows. It has no default, because the library deletes files there and the tests
of a package have no sandbox. `KoroApp` calls `LibraryFiles.use` before the store opens; the tests get a temporary
folder from the trait `.temporaryLibrary`. Without either, `LibraryFiles.current` stops the process.

Large files of one use, such as a backup to share or one being restored, go into a `ScratchFolder`: the next launch
removes what is left there. Do not prepare files beside the library's audio: after a crash nothing tells them from audio
whose store was lost, which must not be deleted.
