# Phase 5: sync and backup

**Agreed before code** (1 January 2027).

**State:** 5a is built: `koro-sync`, with a plain folder, and `koro-cli sync`. 5b is built: the settings have the
folder, a sync by hand and what came of it, and all imports wait for files that are in iCloud alone. The developer synced an iPhone and a Mac by hand through a
real iCloud Drive (1 January 2027). Staging on another disk than that of the app is not tried. 5c is built: automatic sync, freeing the
copies of iCloud Drive, cleaning up, and forgetting a device. The developer tried it with an iPhone and a Mac in a real iCloud Drive
(1 January 2027): a place read on one reaches the other by itself in about half a minute, both ways. An iPhone publishes two seconds after the app is left. A deleted book of
382 chapters went on both. All copies on the Mac were evicted, and "Delete Now" took 405 files out of the folder and left the 45 that are needed. "Forget Device" is not tried
there, and whether the iPhone evicts its copies was not seen.

**How 5a is tested.** Besides the written cases, three devices change a library at random and share it through a folder that delays, loses and damages files and
refuses new ones, and some go back to an older library or an empty one. At random they also clean up at once and forget each other. In the end all have to say the same and everything has to be whole
(`KORO_SEEDS=100..400 cargo test -p koro-sync histories` tries others). Another test kills a sync at every call to the folder, one after the other.

**Measured on a Mac** with 39 books and 2,232 chapters, in 2,500 files: the first publication takes 17 s and the other device 8.5 s, both mostly to put every file on the
disk for good. A sync without news takes 0.08 s.

The devices of one user share a folder, in which each says what it has. There is no server and no account of Koro. The merge is there since
phase 2b (`phase-2.md`). What is missing is everything around it: the folder, publishing, fetching, the screens, and when to sync. A backup is the same
contents in one file.

koro-swift has all of this (`docs/icloud-sync.md` there), and its rules hold unless a point here says otherwise. Its
`SyncFolderTests`, `FolderSyncControllerTests` and `BackupRoundTripTests` are ported before the code they test.

## Who does what

1. **The core does the sync, in a crate of its own, `koro-sync`.** It knows the files of the folder, publishes, fetches, merges, cleans up, and
   says when the next sync is due. It starts no thread: the app calls it on one, as with `koro-work`.
2. **The app is the folder.** The core sees it through a small interface: list the files, copy one to a path of this device, put one there,
   delete one, wait for a change. A copy can answer "not here yet", and has then asked for the file. Nothing in it speaks of iCloud, so a server
   on the net fits as well. A plain folder on the disk is the first implementation, in Rust: for the tests and `koro-cli`.

## The folder

```
library/<library ID>.json                       made once, by the device that created the library
devices/<device ID>/<SHA-256>.gz                what a device says of its library: its manifest
objects/ab/<SHA-256>                            texts, documents, timings, audio, covers, images
```

3. **No file is ever changed, only added and deleted.** This differs from koro-swift, where a device writes its manifest again under the same name. iCloud then
   makes versions in conflict, and a Mac can know of a new version and go on reading the old one. Both needed code and rules of their own.
   With a name for every publication, the list of files says what is new, and the hash in the name says whether it came whole.
   **Every manifest in the folder is merged, and it does not matter which of a device's is the latest:** an older one only says less. A device deletes its
   earlier manifests once the new one is there, and only those it wrote itself.
4. **The whole manifest is published each time.** Measured with 39 books and 2,232 chapters: 1.4 MB, 290 KB with gzip. At most
   every five minutes while somebody listens, that is 3.5 MB an hour for a large library. So places need no file of their own.
5. **Objects first, the manifest last.** It may still arrive before them, so an object that is not here is waited for.
   A damaged object is named in the manifest of the device that found it, and a device that has the contents deletes it and puts it again. This is the one name that is
   written twice. It does no harm: only one content is right for it, and whoever reads it checks that.
6. **A library is created only by the user's choice,** and the other devices join it. It is created in an empty folder only.
   A file that somebody puts beside a library later is left alone and stops nothing. A folder with two libraries is refused.

## A library that was lost, restored or copied

7. **A device gets a new ID when it finds a manifest under its ID that its library does not know of.** The library notes the name of each before it publishes it.
   One it did not note was written by a later state of it, or by a copy of it. With a new ID that manifest is another device's, and the ordinary merge takes
   what is in it. Once the device has published under the new ID it deletes the manifests it noted under the old one.
   This one rule covers a library started over, an old one from a system backup, and a phone whose contents were moved to a new one. Two copies that both published
   find each other's manifest: both take a new ID, each deletes its own, and a third device has merged both in the meantime, as in 3.
   It replaces two things: the code of koro-swift that compares its own manifest and carries on what has not been taken from it, and the ID in `noBackupFilesDir` or
   the Keychain that `plan.md` asks for. Such an ID would not help with a library that went back to an older state on the same device.
   The price: the manifest of a lost library stays in the list of devices, with its date, until the user forgets it.

## Versions of the format

8. **A manifest of another format is left out, and the screen says which device has to update Koro.** The device goes on publishing its own and merging the
   rest. Nothing of the other format is read, so no place or timing of another text projection gets in: the version of the projection is a part of the format.
   What was left out is merged once both have one format, by the same rules as after a long time offline. Nothing is cleaned up until then.
   In koro-swift one mismatch stops the whole sync before the device publishes, and two devices can refuse each other for ever.
   After the release a newer Koro reads an older format only where it can convert it, as it does its own library.

## One sync

9. **Fetch and merge the others, then publish.** Each manifest is merged as `Library::merge` does it: the records in one change, the audio after them. A read that
   fails there leaves that manifest for the next sync, and then nothing is published. What did not arrive holds back only its own record. Texts come before audio.
   A device publishes only when its library, its shared audio or its list of damaged objects changed, so devices do not answer each other for ever.
10. **Audio is shared once its file is in the folder** (`shared_audio`). While it has not come, a chapter of a book is spoken on the fly, and another
    text says that its audio is missing, as the player does already.
    Removed audio needs no rule here: it is a change of the record, and goes everywhere.
11. **An entry that keeps its recording against another device** (`Merged::blocked`) is named on the sync screen: the other one has another recording, or a text
    the recording does not fit. Both stay as they are until the user removes a recording or changes the text. Only the device whose record is the earlier one tells
    of it: nothing is to be taken on the other.
12. **What is read or played can be deleted by a sync.** The screens close on it as on any deletion. koro-swift waits for the screen, since its screens hold
    live objects.

## When

13. **The times of koro-swift,** decided in the core for both apps: at launch and on return, 15 s after the last change or 5 minutes after the first, 5 s after another
    device published, and after an incomplete sync in 1, 2, 4 and up to 15 minutes. "Sync Now" always works, and automatic sync can be turned off.
    What a sync took from another device is no change of this one (`Changes.are_merged`), so a sync starts no other.
    What another device published is seen by the names of its manifests: no file is opened for that.
14. **When the app is left,** changes that are not published yet go at once, without waiting for downloads. A sync that runs then is told to hurry (`Pace`): it
    waits for nothing more, fetches no more audio and does not clean up. In the background nothing
    is synced, except while Koro plays or makes audio there, and then in the same way.
    A library opened with `-libraryFolder`, for a trial, never syncs by itself: the folder in the settings is that of the user's own library.

## Space

15. **On Apple the local copies in iCloud Drive are evicted** after a sync that misses nothing: the library has its own files.
16. **Objects that no manifest names are deleted 7 days after this device first saw them like that.** The age of the file says nothing: an object can arrive before
    the manifest that names it. As in koro-swift every manifest is read again right before, and one that cannot be read, or a book whose files are not known,
    stops the cleaning. They need not be fetched for that: no manifest is ever changed, so it is enough that the folder lists none which this sync did not read,
    and no earlier one of this device that could not be deleted.
    Since when an object is unneeded is kept in the library, for one shared folder. After a day without a look the device first watches for half an hour. "Delete Now" asks first and
    takes only what an earlier sync had found: what is new can have been put a moment ago.
    **"Forget Device"** deletes the manifests of a device, which would keep its files for ever. It asks first, and once more when something the device shared is
    not here: a file, a recording of its own, a text that does not go with the recording here, its latest manifest, or one that cannot be read.
17. **"Sync Audio" can be turned off on a device,** as in koro-swift. It then puts no audio in the folder and fetches none for a chapter without a file. Recordings are audio like
    any other. Texts, titles and places go on as before.
    Audio that is missing here is looked for by the device's own records, so it still comes when the device that made it was forgotten.
    Audio that replaces a file here is still fetched, with its record: the merge keeps what plays until the other is there, and would wait for ever.
    What is not fetched on purpose is nothing missing: the sync counts as complete.
    An hour takes 22 MB, a book often 200 MB, and iCloud gives 5 GB for nothing. A full iCloud stops places and notes too.

## Backup

18. **A backup is a zip with one manifest and its objects,** so it needs no format of its own. All audio that is on the device is in it, recordings too, but no models and no jobs.
    Audio that is missing or damaged is left out, and the screen says of how many texts. The screens offer "Back Up" and "Restore" on both systems.
19. **A restore is checked first and then taken whole or not at all.** It is not `merge`: all its files are copied first, and then one change takes the records and the files
    together, so a full disk leaves the library as it was. It shares the comparing of records and has rules of its own, those of koro-swift: it takes no deletions, the later text wins,
    and what was deleted here comes back, also on the other devices.
20. **Audio removed after the backup was made stays removed** when the backup is restored into the same library: the removal is the later change, and the
    user was asked. An empty library gets all the audio of the backup.

## Android

21. **iCloud Drive has no Android side, so an Android phone needs another place,** and the devices that share with it have to use the same one.

| Place | For it | Against it |
|---|---|---|
| Google Drive, by its API | Nearly every Android phone has an account. Works on iPhone and Mac too. The rights to the app's own files are "non-sensitive" for Google, without its security assessment | A project at Google, a sign-in, a network client, and a dependence on Google |
| WebDAV, such as Nextcloud | No company, no registration | Few people have a server. The user types an address and a password |
| A folder on the phone, kept by Syncthing | No network code in Koro | A second app to set up on every device; iOS hardly lets it run in the background |

Choosing a folder of Google Drive in Android's own dialog, as on iOS with iCloud Drive, is reported not to work: Drive does not offer its folders there. That is to be
tried on the Redmi, as it would be the cheapest way.

**Decided:** Google Drive, for all three systems beside iCloud Drive. Before anything of it is built, a small trial shows whether the iPhone and the Redmi see each other's files
under one project at Google: its documentation does not say so clearly.

## Steps

iCloud comes first, and Android once iCloud is done completely.

1. **5a. The core.** `koro-sync` with the plain folder, and `koro-cli sync`. Three devices sync in every order through a folder that delays, loses and damages
   files, and are killed in the middle.
2. **5b. iCloud Drive on iPhone and Mac,** started by hand, with its screen. The imports get `NSFileCoordinator` here too.
3. **5c. Automatic sync,** eviction, cleaning up, forgetting a device.
4. **5d. Backup,** in the core and in both apps. The developer's library on the Mac is real: it syncs only once it has a backup.
5. **5e. Android:** the trial with Google Drive, and with its folder in Android's own dialog, then the screen of 5b and the automatic sync.

**Check:**

- A backup made on each system restores on the other: books, notes, places, audio and recordings.
- iPhone and Mac in real iCloud Drive: both ways, offline, left right after an edit, deletions, a library started over, while reading and while listening. The trials
  on the Mac use a library of their own, never the developer's.
- iPhone and Redmi, both ways.

## Decided

1. **Android (21)** syncs in this phase and not in phase 6, through Google Drive, if the trial succeeds.
2. **"Sync Audio" is a switch (17),** on at first.
3. **The differences from koro-swift:** files that never change (3), a new ID in place of comparing with its own manifest (7), another format that does not stop the
   sync (8), a sync that waits for no screen (12).
