# Sync through an iCloud Drive folder

The only sync of the app. The devices share a folder of iCloud Drive that the user picks once on each of them; the system
moves the files. No iCloud entitlement is used, so it works with an unsigned IPA, in LiveContainer and in a Mac app
signed ad hoc. [The probe](../experiments/icloud-folder/README.md) checked this on devices on 22 December 2026.

Status: steps 1 to 9 of the plan below are written. The app has not been checked in iCloud Drive on devices yet: that is
done at the end, for all steps together.

## The folder

```
library.json              the library's id
devices/<device ID>.json  what a device says about its library
objects/ab/<SHA-256>      texts, documents, audio, timings, images
```

- **One writer per manifest.** A device writes only its own, and only when the library's contents changed. `generation`
  then grows by one. Of versions in conflict, the highest generation is read. While one
  of them cannot be read, the manifest counts as one that is not here yet: it can be the newest. A device's own is an
  exception when what it read is the last generation it published. For its own it waits three syncs and a day at least,
  and then goes on with what it can read: nothing would be synced otherwise.
- **Objects are immutable** and named by their hash. They are staged outside the folder and moved in whole, and checked
  against their name before use. A manifest is published after the objects it names, but can arrive before them: an
  object that is not here yet is waited for, not an error of the sync.
- **A damaged object** is named in the manifest of the device that found it (`damagedObjects`), since a device never reads
  what it already has. One that has the contents checks the object and puts it again.
- **A folder in the Trash is lost access**: a bookmark follows it there. How iOS places a deleted iCloud Drive folder is
  not checked on a device yet.
- **A library is created only by the user's choice**, on the first device; the others join it. `library.json` missing
  beside Koro's other files means the library is still arriving. Two library files are reported, never chosen from. A
  folder with files of the user's own is refused.
- **Versions are checked first.** Every manifest that can be read declares the versions in
  [the data model](books-data-model.md#versions). One mismatch refuses the whole sync before the store changes. A
  manifest that is not downloaded yet is checked at the sync that reads it.
- **A manifest that names a record twice** is damaged and refused, like one that cannot be decoded.
- **A device's own manifest** is refused too when it is damaged or of another version, before anything changes: publishing
  would replace it, and it can be the only one that names records of a lost library. The user can have a damaged one
  replaced from the sync screen. One of another version is refused like any other device's.
- **Another version of it that comes during a sync** is not replaced unread: the sync starts again and merges it first.
- **A generation or a record's version too great to count on from** is damage: Koro never gets there.

## Code

In `Packages/KoroLibrary/Sources/KoroLibrary`, except the screen in `Koro/`.

| File | Responsibility |
|---|---|
| `Sync/SyncFolder.swift` | Files of the folder: coordinated access with bounded waits, download, eviction |
| `Sync/DeviceManifest.swift` | `library.json` and a device's manifest around `SyncManifest` |
| `Sync/FolderMerge.swift` | Merging the other devices' manifests with objects from the folder |
| `Sync/FolderPublisher.swift` | Publishing this device's objects and manifest |
| `Sync/FolderCleanup.swift` | Deleting objects nobody needs |
| `Sync/FolderSync.swift` | One whole sync |
| `Sync/FolderSyncController.swift`, `Koro/FolderSyncSection.swift` | The app's side: choosing the folder, running a sync, showing its result |
| `Sync/DeviceIdentity.swift` | This device's ID and name. The ID outlives updates and must not change: it names the manifest |
| `Sync/SyncLog.swift` | The diagnostics log of the sync screen |
| `Sync/SyncEngine.swift`, `SyncManifest.swift` | One run of the merge, and what a manifest holds |
| `Sync/MergeFolders.swift`, `MergeBooks`, `MergeEntries`, `MergeArrivedEntries`, `MergeNotes` | The merge of each kind of record |
| `LibraryRecords.swift` | The records of folders, entries and notes, which backups use too |
| `Sync/AutomaticSync.swift`, `SyncSchedule.swift` | Automatic syncs, and when the next one is due |
| `Sync/OwnSave.swift` | Tells a sync's own saves from changes |
| `Sync/ItemsInUse.swift` | What screens show, which a sync does not delete |
| `Sync/SyncFolderAccess.swift` | The bookmark, the connected library and the last published generation |

## Merge rules

The same on every device, whichever merges first; `SyncConvergenceTests` runs them on three devices in every order.

- **Records.** The higher version wins, then the later `updatedAt`, then the greater contents: only what the user sets is
  compared, not what a device may keep or still wait for.
- **Deletions.** A tombstone wins over a live record of the same version or a lower one. A record of a higher version
  comes back. A merge takes a tombstone in the version it has.
- **Folders** are deleted with everything in them, also what another device changed or added meanwhile. A folder that was
  changed after the deletion stays, with what is in it.
- **Fields with a date of their own** (position, resume entry, last activity, voice, finished) merge by that date.
- **A note's place** follows from the text and moves no version, so it never wins over a comment edited elsewhere. A place
  made in the very text a device has is taken as it is.
- **Tombstones** are always written and never removed: an old manifest in the folder would bring back what was deleted.
- **Files a merge replaces or deletes** go only after the library is saved: until then the store names them.
- **A failed read stops the merge** before anything changes. It must not look like an empty library. A read that fails
  later, when a record or a book is applied, leaves that one for the next run, and the run fails. Books deleted elsewhere
  go first, each saved together with its tombstones, so such a deletion holds whatever fails after it.
- **Restoring a backup** of what was deleted here removes the tombstone and outranks it. Folders, entries and notes keep
  their versions in a backup, so an edit that exists only there wins over what was published before it.
- **Recordings** are the exception: two devices with different recordings of one entry each keep their own, since either
  may be the only copy.

## Merging from the folder

`FolderMerge` merges the other devices' manifests one after another. `SyncEngine` says which objects it waits for, and
each is fetched and checked against its hash.

- **Nothing is remembered between runs.** A record's version moves only when the record is applied, so a run that ends at
  any point is worked out again by the next one. Each run has pending state of its own.
- **Objects are asked for together** and taken as they arrive. The wait ends when nothing has arrived for a minute, or two
  with audio, and then this device's library is published. iCloud goes on, and the next run takes the rest.
- **One missing or unreadable object holds back its own record only.** A book is taken whole or not at all.
- **Texts come before audio.** A new entry, or a chapter of a new book, is taken with its audio missing, and missing audio
  is fetched after the texts of every device. Audio the user freed is not.
- **Audio that replaces other audio** is awaited with the rest of its record, so what plays stays until then. The record
  says whether the audio was shared when it was published (`audioIsShared`); if not, and it is still not in the folder,
  the record is taken without it.
- **Covers.** A folder remembers the cover it lacks (`awaitedCoverHash`) and shows the old one until it arrives.
- **An edit made while a download runs** is newer than the record that waited, which is then dropped.

## Publishing

`FolderSync` is one whole sync: it checks the library and every manifest's versions, merges the other devices, then
`FolderPublisher` publishes this one. A run that fails publishes nothing.

- **Only what is saved is published**, objects first and the manifest last. Objects already in the folder are not read.
- **An interruption** leaves whole objects and the previous manifest. The next run puts what is still absent. Every
  book is checked for all of its files, whoever put them: iCloud brings files in any order, and some can get lost.
- **A change during publication** starts it over if the contents a record names are gone. Otherwise the manifest describes
  the library as it was at the start, and the next run publishes the change.
- **A record whose contents here are not what it says** is left out and reported. Others are published; a book is left out
  whole. Audio that is not here or is damaged only makes its record say so (`audioIsShared`).
- **Nothing changed, nothing written.** Devices do not answer each other's manifests with new ones.

## In the app

`FolderSyncController` holds the folder and runs one sync at a time; `FolderSyncSection` shows it on the sync screen.

- **Stop** also drops what the user asked for while the sync ran, such as a cleanup.
- **This device's ID** is not replaced when the system does not tell the vendor's, before the first unlock after a restart.
  Without a stored one nothing is synced until then.
- **A picked folder changes nothing** until the user creates a library in it or joins the one there. Access that was lost
  is restored by picking the same folder again.
- **A library that was erased or lost**, or replaced by an old backup, takes back what this device published itself: records
  the merge would take, later fields with a date of their own, and files that are missing here. Its manifest can be the
  only one that names them. A record that cannot be taken yet, because a file of it has not come, stays in the manifest
  as it was published, and the next sync asks again. So does a deletion that waits for a screen. So a library started over after
  a failure stays connected and is filled again by the next sync.
- **Sync Audio** off, this device puts no audio in the folder and fetches none that is missing. Audio that replaces a
  file here still comes with its record. Audio nobody has shared is not reported as on its way.
- **Erasing the library** disconnects the folder first and publishes nothing, so nothing is deleted elsewhere.
- **LiveContainer** needs the app's setting "Fix File Picker" for the folder picker. The legacy one gives a copy, which is
  refused.

## Automatic sync

`AutomaticSync` runs the syncs nobody asked for and `SyncSchedule` says when. The user can turn it off.

- **When.** At launch and when a folder is connected. 15 seconds after the last change here, or 5 minutes after the first
  one when they do not stop: playback saves its place all the time. 5 seconds after another device published. After a run
  that did not bring everything, in 1, 2, 4 and up to 15 minutes.
- **Another device published** when the dates or sizes of the other manifests differ from those the last run found, or one
  is not current here (`SyncFolder.Stamp`): the Mac can know of a new version and keep the old file, date included, until
  somebody reads it (seen on 23 December 2026). `NSFilePresenter` also tells of this device's own files and of every step of a transfer, so it is
  only a reason to look. So are returning to the app and an interval of a minute.
- **A sync starts no other.** Its own saves are marked (`OwnSave`), and a run that changes nothing publishes nothing.
- **What a screen shows is not deleted under it** (`ItemsInUse`): a view that reads a deleted model traps. The deletion waits
  for the screen to close, and an edit made meanwhile wins over it. Editors save only what the user changed, over what a sync brought meanwhile.
- **Leaving the app on iOS** ends the watching, since other processes would wait for a suspended app. Changes not published
  yet go at once, without waiting for downloads, in the time the system gives. What that sync left is taken at the
  return. Launched in the background, the app syncs nothing until it is opened.
- **Quitting on the Mac** waits up to 5 seconds for changes that are not published yet.

## Space

The library keeps its own files, so the folder's copies on this device are only on their way through.

- **After a sync that misses nothing** the local copies of all objects are removed with `evictUbiquitousItem`: the objects
  stay in iCloud. One that is not uploaded yet stays, and is removed at a later look, every minute. After an incomplete
  sync nothing is removed: a book that waits for its last file needs the others again.
- **Once per launch.** If the system brings a copy back, or keeps the folder downloaded, it stays.
- **Manifests stay downloaded.** They are small and every sync reads them.
- **The sync screen** shows what the objects take in iCloud and what their copies take here. Copies can share their blocks
  with the library's files (APFS clones), so the second can be more than removing them would free.
- **Freeing a chapter's audio in Koro** is another action: it removes the library's own file.

## Cleaning up

`FolderCleanup` deletes objects that no manifest names, at the end of a sync.

- **After 7 days.** Each device remembers since when it has seen an object that nobody names (`Unneeded`), not how old the
  file is. iCloud can bring an object before the manifest that names it, and it then looks the same. After a day without a
  look the device first watches for half an hour: iCloud may have brought nothing while the app was closed.
- **As things are now.** The objects are listed and then every manifest is read again, since the merge and the publication
  can take long. What this device's library names is kept too, also in records it could not publish.
- **Only when everything is known.** With a manifest that is not here, or a book whose files are not listed
  (`bookResources`), nothing is deleted. Nor in the short sync when the app is left.
- **At once** when the user asks ("Delete Now…"), what an earlier run had found: a file another device has just put is not
  named yet. The question names the devices that were found: on a device that just
  joined, iCloud may not have listed all the manifests yet.
- **A mistake heals** where the contents still are: every publication puts back the objects its manifest names and the
  folder lacks. Audio freed on every device cannot come back.
- **Forgetting a device** deletes its manifest, which would keep its files for ever. Only after a sync that took
  everything it published, its own recordings included, unless the user agrees to lose the rest: a device that broke
  before its last upload could not be forgotten otherwise. A manifest that is damaged or of another version stops every
  sync, so it is deleted before the others are read, when the user agrees. If it comes back, it publishes again, and tombstones keep what was deleted from returning.

## Decisions for the next steps

- **After a change of a format version** two devices can refuse each other for ever: each is stopped by the other's old
  manifest before it publishes its own. Versions are not raised before the release; this must be settled before that.

- **Audio.** Freeing audio in Koro, evicting an object's local copy and deleting the object are three different actions.

## Plan

1. The folder, its library and the devices' manifests. Done.
2. Merge rules that converge, permanent tombstones, tests with three devices in every order. Done.
3. The merge without the network: what it needs is asked from the folder. Done.
4. Publishing objects and manifests; resuming after an interruption. Done.
5. A manual sync with its screen. Done.
6. Removing peer sync, Bonjour and the local network permission. Done.
7. Automatic sync: at launch, on return, after changes, on the folder's change notifications and at an interval, through
   one coordinator. Done.
8. Evicting local copies, showing the space used, documentation and the benches. Done.
9. Cleaning up objects and forgetting a device. Done.
10. The checks on a Mac and an iPhone in iCloud Drive: both ways, offline, after a relaunch, during reading and playback.
