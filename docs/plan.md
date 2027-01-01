# Koro on a Rust core: the plan

Draft of 26 December 2026. Phase 0 is done ([results](phase-0.md)), and phase 1 too, except for the developer's look at
some entries in Markdown ([results](phase-1.md)). The code of phase 2a is there,
and its checks by hand are left ([state](phase-2.md)). The merge of phase 2b is done. Phase 3 is done but for some checks before the release ([state](phase-3.md)).
Phase 4 has begun ([page](phase-4.md)).

Koro becomes one Rust core with two native apps: SwiftUI for iOS and macOS, Jetpack Compose for Android. The behaviour
comes from [koro-swift](../../koro-swift), which stays the reference until the new app replaces it. Alignment comes from
[speech-align](../../speech-align), speech from the fork of [xn-ptts](../../xn-ptts).

| Source | Commit this plan was written against |
|---|---|
| koro-swift | `30613f1`, branch `nested-folders`: 7 commits ahead of `main` and only on this Mac |
| xn-ptts | `cdc43e1`, in the branch `koro-integration`. Now `90a02e5`, tag `v0.10.2-koro.1` (29 December) |
| speech-align | `23d9c7c` |

Systems: iOS 27 and macOS 27, as koro-swift, since its screens are reused. Android 13, the system of the test phone.

## The rule for the boundary

**The core decides and stores. The app shows, plays and talks to the system.**

| Core (Rust) | App (Swift, Kotlin) |
|---|---|
| EPUB, TXT and Markdown import, chapter documents, text projection | Drawing text, selection, scrolling, fonts |
| Library: SQLite, files, commands, positions, notes | Screens and their state |
| Merge and publication of a sync, backup | Access to the shared folder: iCloud coordination, bookmarks, Android storage |
| Alignment, Phonon, text preparation for speech, word timings | Later: Kokoro on Apple (Core ML and Metal, already in Swift) |
| Queue of speech jobs, what Play does, the next chapter, reading place | Audio output, audio session, Now Playing and MediaSession, background work |
| Model manifests, checksums, installation | The download itself, which must go on in the background |
| | AAC encoding: AVFoundation, MediaCodec |

Rules for the interface between the languages:

- **Coarse calls.** The app asks for a whole chapter, a list of a folder, a page of words. Nothing is called per sample,
  frame or word. Sound crosses in blocks; phase 0 finds their size. The first can be short, for a quick start.
- **Values, not live objects.** The app gets immutable snapshots and sends commands. After a change the core says which
  records changed, and the app asks again.
- **UTF-16 offsets.** Swift's `NSRange` and Kotlin's `String` both count in UTF-16, and so do the stored places of
  koro-swift. The core converts from its UTF-8 inside; no byte offset leaves it.
- **Long work blocks the thread it is called on,** and the app calls it from one of its own. It reports progress, can be
  cancelled, and never calls the app while it holds a lock. An engine that is in use answers `Busy`.

## What exists

Lines of Swift without tests, and what becomes of them:

| Part of koro-swift | Lines | Becomes |
|---|---:|---|
| `BookImport` | 3,600 | Ported. No system UI, 114 tests, clear formats: the best first port |
| `KoroLibrary` | 11,000 | Ported, with SQLite in place of SwiftData. The largest and riskiest part, 438 tests |
| `KoroAlignment` | 800 | speech-align replaces the algorithm. Directives such as `{skip: ...}` are ported |
| `KoroModels` | 850 | Manifests and checks ported, `URLSession` stays |
| `KoroKokoro` | 6,700 | Put off. It stays in Swift when it comes back |
| `Koro/` (the app) | 17,600 | Screens stay in Swift and get new data. The rules of playback, queue and speech move to the core |
| `KoroTests` | 13,000 | 608 tests. Those of pure rules are ported. Those of `PlaybackSession` need `AVPlayer` and SwiftData, so they are written again as lists of events and expected commands |

Three facts that shape the work:

- **SwiftData is in the screens.** 24 files of the app import it and pass live `Entry` and `Folder` objects around. The
  screens can be reused, but not unchanged.
- **Phonon is Rust already** (`xn-ptts`): Core ML on Apple, CPU on Android, with word times. The CPU engine can do less:
  it reports no ends of groups, which the refill of the buffer needs, and its speed of speech is fixed when it loads.
- **eSpeak-NG goes away** with speech-align. It is the reason why release builds are under GPL-3.0 today. The model of
  speech-align needs a credit to NVIDIA (CC-BY-4.0).

## Repository

```
crates/
  koro-book       import, chapter document, projection; no files or database of its own
  koro-library    SQLite, files, commands, sync, backup
  koro-speech     engines, alignment, text preparation, stream, models
  koro-playback   what plays, from where, and what comes next; no sound
  koro-work       phase 4: jobs that make audio, and the loaded models
  koro-ffi        the UniFFI interface, the only library the apps link
  koro-cli        import, align, speak and sync from a terminal, for tests without an app
apple/            the Xcode project
android/          the Gradle project
docs/
```

**One native library.** speech-align, Phonon and the core are linked into one binary. Today's `PhononCore.xcframework` is
a Rust static library of its own; a second one in the same app would bring a second Rust runtime and clashing symbols.

## Decisions proposed

1. **Rust everywhere it is shared, no Kotlin Multiplatform.**
2. **UniFFI** for both bindings. Its support for Swift 6 concurrency is partial, so the interface starts with blocking
   calls and callbacks, and each app wraps them in its own `async`. Phase 0 checks this.
3. **SQLite through `rusqlite`,** one writer, one schema written by hand. No ORM.
4. **Markdown entries become chapter documents too.** This changes behaviour. Koro-swift reads only inline Markdown, with
   Apple's parser, so `# Title` is shown with its mark. In the new app it is a heading. A single line break stays a line
   break, since pasted transcripts depend on it. Code and tables have no place in `ChapterDocument`: their text is shown
   as plain paragraphs, line by line, and nothing is dropped. The source Markdown stays stored and editable.
5. **Phonon is the only engine for now,** on both systems (decided 26 December 2026). Kokoro is provided for, not built: a
   voice names its engine, and nothing outside `koro-speech` knows Phonon. The interface for an engine written in Swift is
   made together with Kokoro. On Android Kokoro needs another model format and another pronunciation library.
6. **No import of koro-swift's library, backups or sync folder.** There are no users besides the developer. Formats may
   change wherever that is simpler.
7. **Apple leads, Android follows inside every phase.** Apple has a reference to compare with. Android gets a plain screen
   for each new part of the core, so an interface that only suits Swift is noticed at once.

## Phases

Each phase ends with something that runs. The next one starts after its check.

### Phase 0. Proof of the skeleton

The smallest thing that can show the plan is wrong.

- Workspace, `koro-ffi`, build scripts for an XCFramework and for `jniLibs`.
- One library with speech-align and Phonon, each pinned to a commit.
- Phonon on Android, before anything else:
  - A model folder for the CPU: the q8 weights of Phonon 40m, voices, and the `alignment` line in `config.json`.
  - Ends of groups and the speed of speech, which the fork has for Core ML only: added to its CPU engine, so that both
    engines have one interface.
  - A build without the instructions dotprod and fp16, which the Redmi 10C lacks: the usual build would crash on it.
- Two bare test apps, iPhone and Android: align a chapter with progress and cancellation, speak a chapter and play it
  while it is being made.
- What the interface has to prove: sound crossing in blocks, with its copies and memory measured; cancellation while the
  core is calling the app; Swift 6 strict concurrency without warnings switched off.
- To settle on the way: how the alignment model gets into the Android app. ONNX Runtime is linked into the library there;
  on Apple speech-align is built with `core-ml` only, without it. Changes to its interface are made in speech-align.

**Check:** both work on an iPhone 14 Pro and an Android phone. Known for each: time to the first sound, peak memory, the
size of the library. Three runs for each figure are enough. On Android also one run of 15 minutes without a pause, for
the speed of a warm phone.

**The Redmi 10C is the lower bound:** the app must run, read, play files and speak on the fly on it. Measured: 2.2× real time
for 15 minutes. One build serves every phone, since dotprod is looked for when it runs. See [the results](phase-0.md).

**Stop and think again if** the two Rust parts cannot live in one library, or if groups and speed on Android need more
than small changes of the fork.

### Phase 1. Books

- Port `BookImport`: archive, package, XHTML, notes, links, images, contents, `ChapterDocument`, `TextProjection`.
- TXT and Markdown into the same document.
- The directives of a transcript, from `AlignmentTranscript`: `{title}`, `{skip}`, `{ignore}`, and the parts that are shown
  but not spoken, such as `{unspoken}` and lines in brackets. They are taken from the source before Markdown is read. Their
  use with sound comes in phase 4.
- The identity of a text, as koro-swift has it: SHA-256 of the projected text and the projection version. Places, notes,
  timings and generated audio name the text they were made for. Here: the identity, and the mapping of ranges across an
  edit. What happens to each of them after an edit is in phase 2a. A change of formatting that leaves the projected text as it was, such as bold, keeps the audio; one that changes
  it, such as a new list number, does not.
- New here: the Markdown parser is ours, so an update of it can change the projected text. Its version is pinned, and a
  set of texts with known hashes fails when an update changes one. Such a change is a change of the projection.
- `koro-cli import book.epub`, which prints chapters, text and hashes.

**Check:** the 114 tests are ported. For a set of real EPUBs the text and ranges equal those of koro-swift; every
difference is explained or fixed. Markdown is compared too, on a set of real entries: there differences are expected, and
the developer looks through the list once.

**Watch:** Swift compares and counts strings by grapheme and canonical equivalence, Rust by bytes and scalars. The port
must choose explicitly at every `count`, `==` and character test.

### Phase 2. Library and reading

**2a. The library and the screens**

- Schema, files, transactions and commands from `KoroLibrary`: folders in folders, books, entries, notes, positions,
  covers, deletion. Its rules hold: a new file gets a name of its own, replaced files go only after the save, a failed read
  is never "no such record".
- What a sync needs is in the schema and in every command from the start: `version`, `textVersion`, fields with a date of
  their own, and tombstones that know what was deleted with which folder.
- After a crash the library is whole. Tests end the process after a file is written but before the commit, and after the
  commit but before the old file is deleted; another runs out of space. Files that nothing names are removed at launch
  only when the store opened and was read: audio whose store is lost must not be deleted.
- What an edit of an entry does to its positions, notes, timings and audio, ported from koro-swift with its tests: a note
  that the edit touched is found again by its words, or kept without a place.
- Change notices for the screens.
- Apple: library, book screen, reader and notes on the new core. Android: list, import, and a reader that scrolls through
  a whole book as one text, as the Apple one does.

**Check:** import, read, close, reopen at the same place, on three systems. The largest known book, 4.8 million characters, opens
and scrolls on both systems, on Apple as well as in koro-swift. Android's reader is tried first, before its other screens.

**2b. The merge, without a folder**

- The merge rules of `icloud-sync.md` over records in memory and SQLite, with `SyncConvergenceTests` on three devices.
- No files, iCloud, publication or screen: those are phase 5.

**Check:** the convergence tests pass. If a rule needs another field, the schema changes now, while it is cheap.

### Phase 3. Listening

`koro-playback` holds the rules of `PlaybackSession`, `PlayDecision`, `NextEntry` and the reading place as one state
machine. It takes events (play, seek, ended, interrupted, time) and returns commands (load, play from, save, show). It
holds no player and no clock.

**It starts with [one page](phase-3.md), agreed before code,** that names the events and commands and settles:

- Events are handled one at a time, in order.
- Every command has a number, and what the app reports about it carries that number. A report about a command that is no
  longer current, such as a load that was replaced or a time from before a seek, changes nothing.
- Success and failure of a command are events too, the activation of the audio session included.
- Interruptions and the loss of the audio session are among the events from the start, though 3c tests them.

**3a. A file.** Playing an audio file that is here, moving between chapters, saving the place. `AVPlayer` and Media3.
Until phase 4 makes audio in the app, `koro-cli` aligns a recording and puts it into a test library.

**3b. Speech on the fly.** Phonon: sentences, stream, lead of 1 to 2 minutes, seeking, words for highlighting.
`AVAudioEngine` and `AudioTrack`. The lead is the limit of the buffer. The first loading of Phonon on an iPhone takes about
10 s, later ones 1 s: the app loads it before Play is pressed, or says what it is doing. Memory on the Redmi is measured again here, with
the reader open.

**3c. Away from the screen.** Background, Now Playing and MediaSession, headphones, interruptions.

**Check:** after 3a and 3b, the tests of koro-swift for that part pass against the core. After 3c, half an hour on the
locked Redmi, across chapters; an hour or more of ordinary listening on both phones without a cable before the release.

**Behaviour is ported as it is.** No new playback features here. In a book, Next and Previous open the other chapter at
its beginning, which drops the place it had: a book has one current place. On screen the app asks first, from the lock
screen it does not. An item of the contents starts at the section it names. In a collection every entry keeps its place.
Previous never restarts the current entry. This is the phase with the most to lose.

### Phase 4. Audio that stays

- The queue of jobs, generation to a file, encoding, alignment with the user's recording, removing audio.
- Before an alignment the app makes the final file, as today: it cuts the start (`{skip}`), changes the tempo and encodes
  AAC, with the system's means. A file that fits already is only copied. The core aligns that final file. Why there is no Opus
  is told in [the page of the phase](phase-4.md). It silences the `{ignore}` ranges in the
  samples it gives to the model; no second file is made.
- Model downloads with checksums on both systems.
- Android gets what its library still lacks: folders, writing and editing entries, all notes, the style of the text. Phase 5 needs it, to
  try a sync in both directions.

**Check:** a book generated and a book aligned on each system; the app killed in the middle leaves no half-made
audio in the library, and the job starts again.

After this phase the Apple app can replace koro-swift for a user with one device who does not need Kokoro.

### Phase 5. Sync and backup

- Port the manifests, publication, fetching of objects and cleanup around the merge of phase 2b.
- The core sees a folder through a small interface: list, read, put, delete, "is it here yet". iCloud Drive is its first
  implementation, in Swift.
- Backup and restore.
- On Android the ID of the device goes into `noBackupFilesDir`: the library moves to a new phone, and two phones must not
  have one ID.

**Check:** iPhone and Mac in real iCloud Drive; a backup made on one system restores on the other.

### Phase 6. Android as a product, and release

- The look of the Android screens brought to the level of the Apple app, and sharing. What they can do is there since phase 4.
- The shared folder for Android, as decided below.
- Licenses, release builds, documentation. koro-swift is archived.

## Risks

| Risk | What is done about it |
|---|---|
| Porting the library quietly changes a sync or deletion rule | Tests are ported before the code they test; rules are taken from its README and `icloud-sync.md` |
| The playback state machine comes out harder than the Swift class | Design page first. Fallback: only the decisions live in the core and each app has its own session |
| Slow Android phones cannot speak in real time | Measured in phase 0. They can still play aligned audio, or audio generated ahead |
| Compose cannot show a whole book as one text, with selection across paragraphs | It can: tried with the largest book in an emulator. Scrolling on the Redmi is still to be seen |
| Sentence splitting differs from Apple's `NLTokenizer` | One splitter in the core for all systems, compared on real chapters |
| Three toolchains for one developer | One script per system, the same in CI. No generated code is edited by hand |

## Open questions

1. **How do an iPhone and an Android phone sync?** iCloud Drive has no Android side, and Google Drive is reported not to
   offer whole folders to other apps. Candidates: WebDAV (such as Nextcloud) from the core, a local folder kept by
   Syncthing, the Google Drive API. Proposal: decide before phase 5, and keep the core's folder interface free of iCloud.
2. **On which phone is speech on the fly promised?** The Redmi 10C is the lower bound for the rest. It takes 230 s to align
   a 56-minute chapter; an iPhone 14 Pro takes 10 s. Answered after phase 0.
3. **Does the Mac app stay in the first version?** The plan assumes so, as it shares nearly everything with iOS.

## Before phase 0

Rust 1.100 with its iOS and Android arm64 targets, the Android SDK, the NDK and a JDK are installed. The last two come from
Homebrew and are not on the path, so the build script has to name them. `cargo-ndk` is missing.

**The name.** The new app takes `ghotriw.Koro`. On the iPhone the old one gets another bundle ID in LiveContainer. On the
Mac the old app is deleted, together with its data in `~/Library/Containers/ghotriw.Koro`, which the new one would find.

`ghotriw/koro` on GitHub is the old project too. The Homebrew cask and the README point at its releases, so they change
together with the rename.
