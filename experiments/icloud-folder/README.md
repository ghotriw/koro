# An iCloud Drive folder instead of peer sync: step 0

A separate app that checks whether Koro can sync without a paid certificate, through a folder of iCloud Drive that the
user picks. It uses none of Koro's code. The design that follows from it is in
[docs/icloud-sync.md](../../docs/icloud-sync.md).

    ./build.sh mac 1      dist/mac-1/FolderProbe.app, signed ad hoc as Koro's releases are
    ./build.sh ios 1      dist/FolderProbe-1.ipa, unsigned, for SideStore and LiveContainer
    APP_SCOPE=1 ./build.sh mac 3     the same with the com.apple.security.files.bookmarks.app-scope entitlement

The second argument is the build number. Needs xcodegen. The log survives a relaunch; "Share Log" gives all of it.

## Steps

Create an empty folder `Koro Probe` in iCloud Drive and wait until both devices show it.

1. **Exchange.** On the Mac and the iPhone: Choose Folder → `Koro Probe`, then Write Marker. Leave both apps open.
   Passes when the green line "Two-way exchange" shows on both. It shows only after the other device has read this very
   marker, so a local copy of the folder cannot produce it.
2. **Relaunch.** Force quit the app and open it. It reads its previous marker back from the folder and writes a new one.
   Passes with "✓ This device's marker was read back" **and** a new green line.
3. **Large file.** Mac: Write 100 MB. When File States shows `uploaded=true`, iPhone: Verify Objects. Passes with "hash
   matches". Then the other way round.
4. **Eviction.** Evict Objects, then File States (`onDisk` near zero), then Verify Objects. Sync does not depend on it.
5. **Offline.** iPhone in airplane mode: Write Marker, and Verify Objects with an evicted file. Turn the network on.
   Passes when the wait ends in an error without freezing the interface, and all goes through once online. A download
   waits up to 10 minutes, access to a file up to one more.
6. **Mac update.** Quit build 1 and open `dist/mac-2/FolderProbe.app`. Passes with "Bookmark made by build 1.0 (1)
   resolved", the previous marker read back and a new exchange. If not, repeat 1 and 6 with builds 3 and 4 made with
   `APP_SCOPE=1`.
7. **SideStore.** Install build 1, choose the folder, refresh the signature, open. Then install build 2 over it. Each
   passes as step 2 does. Compare `device` and `identifierForVendor` in the log before and after.
8. **LiveContainer.** The app's setting "Fix File Picker" (`fixFilePickerNew`) is required: the folder did not open
   without it. It gives the system LiveContainer's identifier and does not copy the folder. The older "(Legacy) Fix File
   Picker" (`doSymlinkInbox`) copies what is picked: expect "✗ COPY", or no two-way exchange. Press Write Marker after
   every choice of a folder, which clears the earlier confirmation.

## Results

22 December 2026, a Mac (ad hoc build) and an iPhone (LiveContainer), both on version 27.2.1. An empty cell was not
checked.

| Check | Mac | iPhone (SideStore) | iPhone (LiveContainer) |
|---|---|---|---|
| 1. Exchange both ways | yes | | yes |
| 2. Relaunch | yes | | yes |
| 3. 100 MB | sent; receiving: | | received in 9.7 s, hash matched; sending: |
| 4. Eviction and a new download | | | yes: `onDisk=0`, then downloaded again, hash matched |
| 5. Recovery after a lost network | | | |
| 6. New ad hoc build | yes, without `bookmarks.app-scope` | — | — |
| 7. New signature and build | — | | build 2 over 1: yes; new signature of LiveContainer itself: |
| 8. Choosing the iCloud Drive folder | yes | | "Fix File Picker" on: yes; off: did not open; Legacy: |

Observed with both apps open:

- A small file arrives in about 5 seconds either way, by the devices' clocks.
- `NSFilePresenter` reports the other device's changes on both platforms. It also reports the app's own writes and
  changes of their iCloud state, several times each: a sync started by it must join these and ignore its own files.
- A file that is not on the device is listed under its own name and full size (`NotDownloaded`, `onDisk=0`), not as
  `.name.icloud`. `startDownloadingUbiquitousItem` and `evictUbiquitousItem` work without iCloud entitlements.
- The device ID, `identifierForVendor` and the bookmark survived a new build in LiveContainer.
