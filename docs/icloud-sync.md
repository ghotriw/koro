# Sync through an iCloud Drive folder

Replaces peer sync. The devices share a folder of iCloud Drive that the user picks once on each of them; the system
moves the files. No iCloud entitlement is used, so it works with an unsigned IPA, in LiveContainer and in a Mac app
signed ad hoc. [The probe](../experiments/icloud-folder/README.md) checked this on devices on 22 December 2026.

Status: step 1 of the plan below is done. Nothing in the app uses it yet, and peer sync works as before.

## The folder

```
library.json              the library's id
devices/<device ID>.json  what a device says about its library
objects/ab/<SHA-256>      texts, documents, audio, timings, images
```

- **One writer per manifest.** A device writes only its own, and only when the library's contents changed. `generation`
  then grows by one. Of versions in conflict, the highest generation is read.
- **Objects are immutable** and named by their hash. They are staged outside the folder and moved in whole, and checked
  against their name before use. A manifest is published after the objects it names, but can arrive before them: an
  object that is not here yet is waited for, not an error of the sync.
- **A damaged object** is replaced by a device that has its contents, when that device's copy in the folder is downloaded.
  One that is not downloaded is judged by its size alone.
- **A folder in the Trash is lost access**: a bookmark follows it there. How iOS places a deleted iCloud Drive folder is
  not checked on a device yet.
- **A library is created only by the user's choice**, on the first device; the others join it. `library.json` missing
  beside other files means the library is still arriving. Two library files are reported, never chosen from.
- **Versions are checked first.** Every manifest that can be read declares the versions in
  [the data model](books-data-model.md#versions). One mismatch refuses the whole sync before the store changes. A
  manifest that is not downloaded yet is checked at the sync that reads it.

## Code

| File | Responsibility |
|---|---|
| `Koro/Sync/SyncFolder.swift` | Files of the folder: coordinated access with bounded waits, download, eviction |
| `Koro/Sync/DeviceManifest.swift` | `library.json` and a device's manifest around `SyncManifest` |
| `Koro/Sync/SyncFolderAccess.swift` | The bookmark, the connected library and the last published generation |

## Decisions for the next steps

- **Equal versions.** Today a live record and a tombstone of the same version each stay where they are, for ever. The
  higher version wins; at the same version a tombstone wins over a live record, and of two live records the later
  `updatedAt`, then the greater hash of their contents. Fields with a date of their own keep their rules.
- **Tombstones** are always written and never removed: an old manifest in the folder would bring back what was deleted.
- **A failed fetch stops the merge.** It must not look like an empty library.
- **Erasing the library** disconnects the folder first and publishes nothing.
- **Audio.** A device publishes audio it has, and fetches what is missing unless the user freed it. `wantsAudio` goes. A
  chapter whose audio is nowhere is taken with its text. Freeing audio in Koro, evicting an object's local copy and
  deleting the object are three different actions.
- **Objects are not deleted automatically.** An object without a visible reference may belong to a manifest that has not
  arrived. A book's resources are named in its `BookDataPayload` too, not only in the manifest.
- **Restoring a backup** of a deleted folder or entry must remove its tombstone and outrank it, as notes already do. Today
  the next sync deletes what was restored.
- **Covers.** A folder takes the peer's version before its cover arrives and does not ask again. This must be fixed for a
  sync that can be interrupted.

## Plan

1. The folder, its library and the devices' manifests. Done.
2. Merge rules that converge, permanent tombstones, tests with three devices in every order.
3. The merge without the network: what it needs is asked from the folder.
4. Publishing objects and manifests; resuming after an interruption.
5. A manual sync with its screen; Mac and iPhone checked.
6. Removing peer sync, Bonjour and the local network permission.
7. Automatic sync: at launch, on return, after changes, on the folder's change notifications and at an interval, through
   one coordinator. Checked during reading and playback.
8. Evicting local copies, showing the space used, documentation and the benches.
9. Cleaning up objects and forgetting a device, designed together.
