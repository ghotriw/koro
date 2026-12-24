# Repository Guidelines

## Project Structure

Open `Koro.xcodeproj` and select the `Koro` scheme. App code lives in `Koro/`. Start with `KoroApp.swift` for startup, `PlaybackSession.swift` for playback and `ReaderView.swift` for transcript interaction. Book creation lives in `Koro/BookCreation/`.

`Packages/KoroLibrary/` holds the library: `Models.swift` for SwiftData models, `AudioLibrary.swift` for every change of an entry’s audio file, `LibraryTransaction.swift` for storing a change together with its files, `LibraryCommands.swift` for the user’s changes to folders, entries and notes, `LibraryRecords.swift` for what sync and backup say about them, `Sync/` and `Backup/`. It knows nothing of screens, playback, speech engines or SwiftUI. Make `public` only what the app uses, and give public value types an explicit `Sendable`. Screens never save, insert or delete by themselves: every change is a command in a `LibraryTransaction`. Read [its README](Packages/KoroLibrary/README.md) before changing how the library is stored.

`Packages/ForcedAlignment/` finds when each word of a text is said in a recording. It is a library of its own: nothing in it may know of Koro. `ForcedAlignment` holds the algorithm and its public API, `ForcedAlignmentApple` the on-device recognizer and `ForcedAlignmentESpeak` the voice with the C bridge to eSpeak-NG. `Packages/KoroAlignment/` is Koro’s side of it: audio conversion, Markdown with its directives, and the preparation of a book’s audio. Each has its tests under `Tests/`. Keep UI assets in `Koro/Assets.xcassets/`. Model pack sources live in `ModelPacks/`, published packs are listed in `Koro/ModelManifests/`, and `Packages/KoroModels/` downloads them.

## Setup, Build, and Run

Swift Package Manager downloads the pinned eSpeak-NG framework, which `Tools/ESpeakNG/build.sh` builds. See [the development guide](docs/development.md#espeak-ng) before changing it. The app downloads Kokoro and Phonon at runtime. Only model maintainers need `./models.sh prepare <kokoro|phonon>` and `./models.sh build <kokoro|phonon>`. See [the model publishing guide](Tools/ModelPublishing/README.md) for verification and publishing. Keep models out of Git.

- `./build.sh ios` builds an unsigned Release IPA at `dist/Koro.ipa`.
- `./run-simulator.sh` prompts for a simulator and build configuration.
- `./build.sh mac` builds the Mac app. See [the development guide](docs/development.md) for platform limitations.

## Architecture and Compatibility

Share business logic across iOS and macOS. Isolate UIKit and AppKit in platform-specific views and services. Keep reusable alignment algorithms in `ForcedAlignment`.

Preserve upstream KokoroSwift compatibility. Change dependency declarations or pins in version-controlled files. Never edit generated checkouts under `build/SourcePackages/`.

Until the first public release with book support, Koro has no users besides its developer and keeps no compatibility with older libraries, backups or peers. Change SwiftData models, file paths, sync and backup formats directly: do not raise format versions, write migrations, backfills or fallbacks for earlier data, or keep optional fields only so that older records read as a default. The developer deletes the store and other devices' data himself when a change needs it. Never delete user data automatically because the store or a file fails to open; report the error instead. Data made by the current build must sync correctly between devices running it and restore from its own backup. The sync protocol, backup format, chapter document schema, text projection and importer have separate versions, and nested formats are versioned independently. Sync checks the protocol, document schema and projection versions; restore checks the backup format, document schema and projection versions. Any mismatch refuses the whole sync or restore with a message before anything changes. The importer version is informational and never refuses anything. Before the release these checks stay, but the versions are not raised. See [the book data model](docs/books-data-model.md#versions). After that release, migrations and older peers must be supported again.

## Coding Style

Use four spaces for Swift indentation, UpperCamelCase for types, and lowerCamelCase for functions and properties. Run `./format.sh` before committing; `.swift-format` holds the rules, and the pre-commit hook in `.githooks/` refuses unformatted Swift files.

## Testing

Run `swift test --package-path Packages/ForcedAlignment`, and the same for `Packages/KoroAlignment` and `Packages/KoroLibrary`. The library’s tests have no sandbox: give every suite and free test that uses `LibraryFiles.current` the trait `.temporaryLibrary`, and never name the user’s own folders. Helpers in `Packages/KoroLibrary/Tests/KoroLibraryTests/Shared/` are compiled into the app’s tests too. Tests of app code live in `KoroTests/` (the folder is synchronized into the target): run `xcodebuild test -project Koro.xcodeproj -scheme Koro -destination 'platform=macOS'`. The iOS Simulator SDK has no Core AI, so simulator builds pronounce without the BART fallback; guard Core AI code with `#if canImport(CoreAI)`. Use Swift Testing with `@Test` and `#expect`. Name tests after observable behavior, such as `markdownRangesUseRenderedUTF16Coordinates`. Include Unicode and Markdown regression cases when changing transcript offsets. For playback changes, verify seeking and word highlighting on device.

Report build results separately from runtime checks. Verify speech generation on a physical iPhone.

## Commits and Pull Requests

Follow the history’s short, imperative subjects, such as “Add interactive simulator launch script”. Describe the user-visible change, link relevant issues, and report commands run and devices tested. Include screenshots for UI changes and flag any unverified behavior.

Update README.md when features or supported platforms change, and [the development guide](docs/development.md) when build commands or dependencies change. When a dependency, a bundled model or borrowed code changes, update [the third-party notices](THIRD_PARTY_NOTICES.md) and `LICENSES/`.

## Agent Instructions

Consult Apple Docs MCP first for Swift, Xcode, and Apple platform questions. Use web search when explicitly requested, required, or when Apple Docs and local tools cannot answer the question.
