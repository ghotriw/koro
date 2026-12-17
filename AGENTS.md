# Repository Guidelines

## Project Structure

Open `Koro.xcodeproj` and select the `Koro` scheme. App code lives in `Koro/`. Start with `KoroApp.swift` for startup, `Models.swift` for SwiftData models, `PlaybackSession.swift` for playback, `AudioLibrary.swift` for every change of an entry’s audio file, and `ReaderView.swift` for transcript interaction. Book creation lives in `Koro/BookCreation/`.

`Packages/SpeechAlignment/Sources/` contains audio processing, alignment algorithms, runtime integration, and the C bridge to eSpeak-NG. Package tests live under `Packages/SpeechAlignment/Tests/`. Keep UI assets in `Koro/Assets.xcassets/`. Model pack sources live in `ModelPacks/`, published packs are listed in `Koro/ModelManifests/`, and `Packages/KoroModels/` downloads them.

## Setup, Build, and Run

Run these commands from the repository root before opening Xcode.

```sh
git submodule update --init Packages/SpeechAlignment/Dependencies/eSpeakNGSwift
```

The command initializes the pinned eSpeak-NG dependency. The app downloads Kokoro and Phonon at runtime. Only model maintainers need `./models.sh prepare <kokoro|phonon>` and `./models.sh build <kokoro|phonon>`. See [the model publishing guide](Tools/ModelPublishing/README.md) for verification and publishing. Keep models out of Git.

- `./build.sh ios` builds an unsigned Release IPA at `dist/Koro.ipa`.
- `./run-simulator.sh` prompts for a simulator and build configuration.
- `./build.sh mac` builds the Mac app. See [README.md](README.md) for platform limitations.

## Architecture and Compatibility

Share business logic across iOS and macOS. Isolate UIKit and AppKit in platform-specific views and services. Keep reusable alignment algorithms in `SpeechAlignmentCore`.

Preserve upstream KokoroSwift compatibility. Change dependency declarations or pins in version-controlled files. Never edit generated checkouts under `build/SourcePackages/`.

Preserve existing libraries when changing SwiftData models, file paths or sync formats. Test migrations on a copy and verify that older peers can still exchange data.

## Coding Style

Use four spaces for Swift indentation, UpperCamelCase for types, and lowerCamelCase for functions and properties. Run `./format.sh` before committing; `.swift-format` holds the rules, and the pre-commit hook in `.githooks/` refuses unformatted Swift files.

## Testing

Run `swift test --package-path Packages/SpeechAlignment`. Tests of app code live in `KoroTests/` (the folder is synchronized into the target): run `xcodebuild test -project Koro.xcodeproj -scheme Koro -destination 'platform=macOS'`. The iOS Simulator SDK has no Core AI, so simulator builds pronounce without the BART fallback; guard Core AI code with `#if canImport(CoreAI)`. Use Swift Testing with `@Test` and `#expect`. Name tests after observable behavior, such as `markdownRangesUseRenderedUTF16Coordinates`. Include Unicode and Markdown regression cases when changing transcript offsets. For playback changes, verify seeking and word highlighting on device.

Report build results separately from runtime checks. Verify speech generation on a physical iPhone.

## Commits and Pull Requests

Follow the history’s short, imperative subjects, such as “Add interactive simulator launch script”. Describe the user-visible change, link relevant issues, and report commands run and devices tested. Include screenshots for UI changes and flag any unverified behavior.

Update README.md when build commands, dependencies or supported platforms change.

## Agent Instructions

Consult Apple Docs MCP first for Swift, Xcode, and Apple platform questions. Use web search when explicitly requested, required, or when Apple Docs and local tools cannot answer the question.
