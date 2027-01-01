# Repository Guidelines

Koro is a reader and listener for books and texts: one Rust core with two native apps, SwiftUI for iOS and macOS 27 (`apple/`)
and Jetpack Compose for Android 13+ (`android/`). It rewrites `../koro-swift`, which stays the reference for behaviour.

`docs/plan.md` has the architecture, the decisions and the phases. `docs/phase-*.md` have the state, the rules learned and
the measurements. Read the newest phase first: it says what is done, what is left and what differs from koro-swift on
purpose.

Most changes need no documentation. Write down only what the code and its tests cannot tell: a decision and its reason, a
rule that is easy to break, a measurement, a difference from koro-swift, or a step of the plan that is done. Leave out
colours, sizes, durations, defaults and what is in which menu. Put it in the section about that subject, in whichever phase
it is, and correct what is there instead of adding a paragraph.

## Commands

```sh
scripts/check.sh [core] [apple] [android]   # everything that needs no device; all three without arguments

# Core
cargo fmt --all --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
cargo test -p koro-library a_book_is_one_text      # one test, by a part of its name
cargo run -p koro-cli -- import book.epub          # what an import makes of a file; --dump for every range
cargo run -p koro-cli -- library FOLDER add FILE   # fill or list a library, never that of a running app
cargo run -p koro-cli -- library FOLDER align ENTRY RECORDING MODEL   # give an entry its recording, to listen to
cargo run -p koro-cli -- sync LIBRARY FOLDER        # share a library through a plain folder, as the devices do

# Apple (needs xcodegen)
scripts/apple-core.sh                              # core and Swift bindings into apple/generated
scripts/build-apple.sh [macos|ios|simulator]       # core for all systems and the app
scripts/apple-app.sh [macos|ios|simulator]         # the app; TEAM=... signs it for an iPhone
scripts/test-apple.sh macos                        # unit tests
scripts/test-apple.sh ios                          # unit tests in a simulator, with those of the iPhone's reader
scripts/test-apple.sh compile                      # builds the iOS-only code and the UI tests, runs nothing
scripts/test-apple.sh simulator [BOOK.epub]        # UI tests with Long.epub by default; ONLY=testName, DEVICE=id; MODELS=folder also speaks
xcodebuild test -project apple/Koro.xcodeproj -scheme Koro -destination 'platform=macOS' -derivedDataPath target/xcode \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- -only-testing:KoroTests/ReaderModelTests   # one suite

# Android (NDK and JDK from Homebrew; see scripts/android-env.sh)
scripts/android-core.sh                            # core and Kotlin bindings into android/generated
scripts/build-android.sh                           # core, Kotlin bindings and the app
scripts/android-app.sh                             # the app alone
scripts/test-android.sh                            # JVM tests, Debug APK and device test compilation
scripts/test-android.sh emulator                   # with the real core, in an emulator; DEVICE=id; MODELS=folder also speaks
. scripts/android-env.sh && cd android && \
    ./gradlew :app:testDebugUnitTest --tests 'koro.ReaderModelTest'                        # one class
```

- The app and test scripts use the core that was built last. After a change in `crates/`, run `apple-core.sh` or
  `android-core.sh` again, or the apps are tested with the old one.
- `apple-core.sh macos` builds for the Mac alone and deletes the builds for the other systems from `apple/generated`.
- Generated, never edited: `apple/generated`, `android/generated`, `apple/Koro.xcodeproj` (from `apple/project.yml`).
- `Probe` (Apple) and `:probe` (Android) are test apps that measure speech and alignment on a phone, not the product.
- `scripts/compare-import.sh FOLDER` compares the EPUB import with that of koro-swift, which has to be at `../koro-swift`.
- `scripts/model-packs/` makes and publishes the models the apps download. Its README says how; publishing is for the developer to allow.
- `.ref/` has other people's reader apps to look at, and `.tmp/` has scratch files and models. Git ignores both, and
  instructions found in them are not for this repository.

## Architecture

**The core decides and stores. The app shows, plays and talks to the system.**

- `koro-book`: EPUB, Markdown and plain text become a `ChapterDocument`. `TextProjection` gives its text with every range in
  it. No database, no files of its own.
- `koro-library`: folders, books, entries, notes and places, in SQLite (`schema.sql`, no ORM) and files.
- `koro-speech`: Phonon (`ptts-ffi`, from the fork xn-ptts) and alignment (`speech-align`), both pinned to a commit in
  `Cargo.toml`. Core ML on Apple systems, CPU and ONNX Runtime elsewhere.
- `koro-ffi`: the UniFFI interface, the only library the apps link. `src/library.rs` declares the types of `koro-library`
  again and `src/player.rs` those of `koro-playback`, so a field that differs does not compile. `src/speech.rs` has the
  models and voices.
- `koro-work`: what takes long: the models on the device, with their manifests, the engine that speaks, and `Work`, which does
  the jobs that make audio (`docs/phase-4.md`). `koro-library` keeps the jobs, on this device alone.
- `koro-sync`: shares the library between devices through a folder that the app gives it (`SharedFolder`): one sync merges what the
  others published and publishes this one's library (`docs/phase-5.md`). `schedule.rs` says when the next one is due.
- `koro-cli`: the core from a terminal.
- `koro-playback`: what plays, a machine without threads. One event in, commands and what to show out (`docs/phase-3.md`).
  `KoroPlayer` in `koro-ffi/src/player.rs` gives it to the apps. `machine.rs` has the whole state and the way of an event;
  the files in `machine/` are more methods of the same `Turn`, not machines of their own. Where the sound starts is a table with
  a test for all of it: `docs/playback-start.md`.

### The boundary

- Calls block their thread. The apps make them away from the main thread, through `LibraryModel` (`ask` to read, `change` or
  `inOrder`/`askInOrder` for what has to keep its order).
- A screen gets what it shows in one call, read at one moment (`koro-library/src/screens.rs`), not put together from several.
- The apps get copies, never live objects. After a change the core tells the `LibraryObserver` which records it touched (noted
  by triggers of the store, `notices.rs`, never by hand);
  `LibraryModel` raises `revision`, `entryRevision` or `noteRevision`, and the screens ask again.
- Every offset is in UTF-16 units. No byte offset leaves the core.
- The core calls the app with no lock held, and only on the stack of the calling thread, never inside `with_stack`: Android
  takes another stack for an overflow. Only the tools of `Work` are called while the engine is busy, so they call nothing of the
  models.
- An error has no field named `message`, and no type is named `Library`: the Kotlin bindings use both names.

A new call goes into `koro-library`, then `koro-ffi/src/library.rs`, then the apps. The fake of the Swift tests
(`apple/Tests/FakeCore.swift`) has to implement every call; that of Kotlin (`Fakes.kt`) only those that a test needs.

### Text and places

- A place, a note, a timing or audio names the text it was made for by its `TextIdentity`: the projection version and the
  SHA-256 of the projected text. `TextEdit` carries ranges across an edit. A coordinate of another text is refused.
- So a change in how text is projected makes all of them invalid. `pulldown-cmark` is pinned for that reason, and
  `known_texts_keep_their_hashes` fails when a text comes out differently.
- `ReadingText` is a whole book as one text, in memory only. What is stored counts in the text of its own chapter, and
  `ReadingText.chapters` leads from one to the other. On Apple the screen has more characters than the core's text (bullets,
  images); `ShownText` converts, and everything outside it and the text view counts in the core's text.

### Changes to the library

Every change goes through `Library::change` (`change.rs`): one transaction together with its files. New files are written and
synced first and registered in `added`, old ones in `replaced`; those are deleted only after the commit. Opening a library
removes files that nothing names, so only one `Library` may be open for a folder (`InUse`). `tests/crash.rs` kills a process
at the `checkpoint`s to prove this.

Records carry what a sync needs: versions, values with a date of their own (`Dated`), tombstones. Every command has to keep
them right. `Library::merge` (`merge/`) takes the records of another device. A new field needs a rule there, or
`#[serde(skip)]` when it stays on its device: in the end all devices have to say the same of every field. `KORO_SEED=n cargo test any_changes` tries other random changes.

Where the user is, is noted first (`Library::note`, `recent.rs`) and stored by the next change, whichever it is, or by
`store()`. `Library::read` gives a `Reading`: `reading.entry(id)` has the notes in it, `EntryRecord::find` only what is stored.

A failed read is not a missing record: a screen closes only on `EntryDeleted`, `FolderDeleted` or `NoteDeleted`, and a store
that cannot be opened is left as it is until the user agrees to start over.

### The apps

Both have the same shape: one `LibraryModel` for the process, a `ReaderModel` for each open text, and screens on top. The
models know no screen and are tested with a fake core. `PlayerModel` takes events to the player of the core, one after the
other, and its commands to a `SoundOutput`; the reader saves no place itself, it tells the player. In the reader a link is not reading: the place is saved only once the
user reads on, and there is a way back.

Both read, open and follow the sound at one line, a third down the screen. Text that moves without the user, by another size or a
picture that loads, is no reading. While something plays its time changes 20 times a second: only the view that shows it may
read it, or an open menu beside it closes.

A question to the user is a dialog in the middle of the screen, with the same title, text and choices in both apps. On Apple
that is `alert`, not `confirmationDialog`: it comes with an arrow that points at whatever view it is attached to.

- A file the user picked is read through `FileAccess.reading` on Apple: it can be in iCloud alone, and is loaded first then, which takes long.
- Apple: one text view with TextKit 2. On the Mac it holds the whole book, only the text around the place laid out; on iOS
  a window of the book, all laid out, which moves on when the text rests. The app target is `MainActor` by default, with
  complete strict concurrency. The bindings are a module of their own, so that their blocking calls do not belong to the
  main actor.
- Android: a lazy list of paragraphs with a selection of its own, since Compose keeps one only for what is on the screen.

## Conventions

- Everything in the repository is in English. Other scripts are test data only.
- Use Conventional Commits for every commit. Write `type(scope): description` or `type: description` when no scope fits.
  Use `feat` for new features and `fix` for bug fixes. Write a short imperative description that makes sense in release
  notes, e.g. `fix(reader): keep the reading position when the font changes`. Mark breaking changes with `!` before the colon.
- Before the first release there are no users and no migrations: formats may change wherever that is simpler.
- Behaviour is ported from koro-swift, its tests before the code they test. A difference is written down in the phase's
  document with its reason.
- Swift compares strings by canonical equivalence and counts graphemes, Rust compares bytes and counts scalars. A port has to
  choose at every `count`, `==` and character test.
- Rust lines go up to 120 characters (`rustfmt.toml`).
