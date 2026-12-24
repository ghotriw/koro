# Koro

Koro is a reader for iOS and macOS that highlights words as audio plays. Paste text, import
a TXT or Markdown file, or import a whole EPUB book. Koro speaks text without audio as you listen.
To keep audio, choose how to make it.

| Mode | What it does |
| --- | --- |
| **Generate** | Generate speech on device with Kokoro or Phonon and save word timings. |
| **Align** | Match the text to an existing audio file, such as an audiobook. |

Tap or click a word to seek to it, select a passage to add a note, or sync your library
between your devices through a folder in iCloud Drive.

![Koro on macOS in dark mode with the current word highlighted in green](docs/screenshot.webp)

## Install

Download the latest build from [Releases](https://github.com/ghotriw/koro/releases/latest).

- **Mac** (Apple silicon, macOS 27 or later): `brew install --cask ghotriw/tap/koro`.
  The app is ad-hoc signed and not notarized. The cask removes the quarantine flag.
- **iPhone and iPad** (iOS 27 or later): the IPA is unsigned. Install it with a
  sideloader that signs it with your Apple ID, such as SideStore or AltStore.

## Run on an iPhone or Mac

Use Xcode 27 or later. Koro requires iOS 27 or macOS 27 for the Core AI
pronunciation fallback. Kokoro synthesizes audio with Core ML.

The speech models and voices are not in the app. It downloads Kokoro from
[ghotriw/koro-kokoro-coreml](https://huggingface.co/ghotriw/koro-kokoro-coreml)
and Phonon from
[ghotriw/koro-phonon-40m-en-coreml](https://huggingface.co/ghotriw/koro-phonon-40m-en-coreml)
when you choose that engine: tap **Download** under the voice list or in
**Settings → Speech Models**, where you can also delete them. Downloads can be
resumed, continue in the background on iOS, and every file is checked by sha256.
The IPA is about 27 MB.

1. From the repository root, initialize the pinned eSpeak-NG dependency before
   opening Xcode.

   ```sh
   git submodule update --init Packages/SpeechAlignment/Dependencies/eSpeakNGSwift
   ```

2. Open `Koro.xcodeproj` and select the `Koro` scheme. In **Signing & Capabilities**,
   select your development team and adjust the bundle identifier if needed.
3. Select your connected iPhone or **My Mac** and press **⌘R**. To check
   playback, generate speech for a short paragraph and tap or click a word
   while listening.

The repository includes the US and GB pronunciation models. The Koro scheme
needs no launch arguments.

Model maintainers build and publish both packs with `./models.sh`. See
[the model publishing guide](Tools/ModelPublishing/README.md).

### Using Koro on Mac

Koro runs natively on macOS. Click a word to play from it. Double-click or
drag to select text, then choose **Add to Notes** from the context menu.
Manual scrolling temporarily pauses automatic scrolling. A selection keeps
it paused until cleared.

The Mac Debug build uses a separate sandbox (`ghotriw.Koro.NativeDebug`).
It does not import your Mac Catalyst library. To run the Release build,
run `./build.sh mac` and open `dist/Koro.app`.

## Publishing the speech models

The app downloads Kokoro and Phonon at runtime. To prepare a local pack or release
a new revision, follow the [model publishing guide](Tools/ModelPublishing/README.md).
It covers clean builds, speech tests, Hugging Face uploads and rollback.

## Build and test

Run these commands from the repository root. The SpeechAlignment package
requires macOS 15 or later for the bundled eSpeak-NG framework.

| Command | Result |
| --- | --- |
| `swift test --package-path Packages/KoroKokoro` | Test Kokoro voice decoding, pronunciation resources and token timings. With `KORO_KOKORO_PACK=$PWD/.tmp/packs/kokoro`, also check the assembled pack. |
| `swift test --package-path Packages/BookImport` | Test the EPUB importer, the chapter document and the text projection. |
| `swift test --package-path Packages/KoroModels` | Test model manifests, downloading, verification and installation. |
| `swift test --package-path Packages/SpeechAlignment` | Run the speech alignment package tests on the Mac. |
| `swift test --package-path Packages/KoroLibrary` | Test the library without the app: models, commands, sync, backup and imports. |
| `xcodebuild test -project Koro.xcodeproj -scheme Koro -destination 'platform=macOS'` | Run the app's `KoroTests` (Swift Testing, hosted in Koro.app) on the Mac. |
| `./build.sh ios` | Build an unsigned Release IPA at `dist/Koro.ipa`. Use Xcode for a signed device run. |
| `./build.sh mac` | Build native macOS Release and replace `dist/Koro.app` only after a successful build and copy. |
| `./build.sh all` | Build the iOS IPA first, then the native Mac app. |
| `./run-simulator.sh` | Choose a simulator and build configuration, then build, install and launch Koro. |
| `./format.sh` | Format the Swift sources with Xcode's `swift-format` and the settings in `.swift-format`. `./format.sh lint` reports violations without changing files. |

Run `git config core.hooksPath .githooks` once per clone. The pre-commit hook then refuses Swift files that are not formatted. Run `git config blame.ignoreRevsFile .git-blame-ignore-revs` too, so `git blame` skips the bulk formatting commit.

## Releasing

Push a version tag to build and publish a release:

```sh
git tag -a v1.0.0 -m "Koro 1.0.0"
git push origin v1.0.0
```

[The CI workflow](.github/workflows/ci.yml) runs the package and app tests on every push
to a branch and on pull requests from forks.

[The release workflow](.github/workflows/release.yml) runs the same tests and builds on
GitHub's Xcode 27 runner: an ad-hoc signed Mac app and an unsigned IPA. It then
publishes `Koro-X.Y.Z-macos.zip`, `Koro-X.Y.Z-ios.ipa` and their `.sha256` files. The
apps get `X.Y.Z` from the tag and the commit count as the build number. A tag with a
suffix, such as `v1.1.0-beta.1`, makes a prerelease of a `1.1.0` build. The Homebrew tap
follows the latest release that is not a prerelease. To test and build without
publishing, run the workflow from the Actions tab and download the apps from the run.

Bump the major version when a release can no longer exchange libraries with older
versions, the minor version for features and new model pack revisions, and the patch
version for fixes. `build.sh` reads the same overrides locally: `KORO_VERSION`,
`KORO_BUILD`, and `KORO_ADHOC_SIGN=1` for the Mac app.

## Project layout

- [Koro](Koro/) contains the SwiftUI, UIKit and AppKit interface, playback and speech
  generation.
- [KoroLibrary](Packages/KoroLibrary/) holds the SwiftData models, the library's
  files, the commands that change it, the import of books and chapters, sync and backup.
- [KoroKokoro](Packages/KoroKokoro/README.md) runs the Core ML pipeline with
  [MisakiKit](https://github.com/ghotriw/MisakiKit) 1.2.x and its bundled English part-of-speech model.
- [PhononTTS](https://github.com/ghotriw/xn-ptts/releases/tag/v0.10.0-koro.3) provides Phonon speech, word timings and resumable source ranges.
- [BookImport](Packages/BookImport/) imports EPUB into chapter documents and projects them into text. See
  [the book support plan](docs/books-plan.md).
- [KoroModels](Packages/KoroModels/) downloads, verifies and removes model packs.
- [SpeechAlignment](Packages/SpeechAlignment/README.md) handles audio preparation,
  transcript mapping and word timing. The app and the
  [iOS benchmark](experiments/swift-espeak-dtw/Tools/iOSBenchmark/) share its runtime.

## License and distribution

Koro is licensed under MIT. The alignment runtime includes GPL-3.0-licensed
eSpeak-NG. The downloaded Kokoro models and voices are Apache-2.0, from
[hexgrad/Kokoro-82M](https://huggingface.co/hexgrad/Kokoro-82M) and
[mattmireles/kokoro-coreml](https://huggingface.co/mattmireles/kokoro-coreml).
The downloaded Phonon models are a Core ML export of
[gradium/phonon-40m-en](https://huggingface.co/gradium/phonon-40m-en), licensed under
[CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/), which forbids
commercial use. Its voices, from
[gradium/phonon-voices](https://huggingface.co/gradium/phonon-voices), are Apache-2.0. Distribution review is pending. Read the
[third-party notices](Packages/SpeechAlignment/THIRD_PARTY_NOTICES.md) before shipping a build.
