# Development

## Build from source

Use Xcode 27 or later. Koro requires iOS 27 or macOS 27 for the Core AI
pronunciation fallback. Kokoro synthesizes audio with Core ML.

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

The repository includes the US and GB pronunciation models. The Koro scheme
needs no launch arguments. The IPA is about 27 MB.

The Mac Debug build uses a separate sandbox (`ghotriw.Koro.NativeDebug`).
It does not import your Mac Catalyst library. To run the Release build,
run `./build.sh mac` and open `dist/Koro.app`.

## Speech models

The app downloads Kokoro from
[ghotriw/koro-kokoro-coreml](https://huggingface.co/ghotriw/koro-kokoro-coreml)
and Phonon from
[ghotriw/koro-phonon-40m-en-coreml](https://huggingface.co/ghotriw/koro-phonon-40m-en-coreml).
Downloads can be resumed, continue in the background on iOS, and every file is checked by sha256.
To prepare a local pack or release a new revision, follow
[the model publishing guide](../Tools/ModelPublishing/README.md).

## Releasing

Push a version tag to build and publish a release:

```sh
git tag -a v1.0.0 -m "Koro 1.0.0"
git push origin v1.0.0
```

[The CI workflow](../.github/workflows/ci.yml) runs the package and app tests on every push
to a branch and on pull requests from forks.

[The release workflow](../.github/workflows/release.yml) runs the same tests and builds on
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

### Licenses in a release

Release builds link eSpeak-NG and are distributed under GPL-3.0. A release must:

- carry `LICENSE`, `THIRD_PARTY_NOTICES.md` and `LICENSES/` inside both the Mac app and the IPA;
- offer the source that matches the build: Koro at the release tag, its dependencies, and
  eSpeak-NG with the scripts that built its framework;
- link to that source in the release notes.

The build scripts and the release workflow do not do this yet, and the exact source of the prebuilt
eSpeak-NG framework is not confirmed. Resolve both before the next public release.

The published Kokoro and Phonon packs have no license files yet. Add them in the
assemble scripts: `check_bundle.py --exact` rejects files it does not know, and `publish_model.sh`
lists every file except `README.md` in the manifest the app downloads by.

When a dependency, a bundled model or borrowed code changes, update
[the third-party notices](../THIRD_PARTY_NOTICES.md) and the texts in [LICENSES](../LICENSES/).
[PhononCore-Rust.txt](../LICENSES/PhononCore-Rust.txt) names the command that lists the Rust
libraries of PhononCore.

## Project layout

- [Koro](../Koro/) contains the SwiftUI, UIKit and AppKit interface, playback and speech
  generation.
- [KoroLibrary](../Packages/KoroLibrary/README.md) holds the SwiftData models, the library's
  files, the commands that change it, the import of books and chapters, sync and backup.
- [KoroKokoro](../Packages/KoroKokoro/README.md) runs the Core ML pipeline with
  [MisakiKit](https://github.com/ghotriw/MisakiKit) 1.2.x and its bundled English part-of-speech model.
- [PhononTTS](https://github.com/ghotriw/xn-ptts/releases/tag/v0.10.0-koro.3) provides Phonon speech, word timings and resumable source ranges.
- [BookImport](../Packages/BookImport/) imports EPUB into chapter documents and projects them into text.
- [KoroModels](../Packages/KoroModels/) downloads, verifies and removes model packs.
- [SpeechAlignment](../Packages/SpeechAlignment/README.md) handles audio preparation,
  transcript mapping and word timing. The app and the
  [iOS benchmark](../experiments/swift-espeak-dtw/Tools/iOSBenchmark/) share its runtime.
