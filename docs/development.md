# Development

## Build from source

Use Xcode 27 or later. Koro requires iOS 27 or macOS 27 for the Core AI
pronunciation fallback. Kokoro synthesizes audio with Core ML.

1. Open `Koro.xcodeproj` and select the `Koro` scheme. In **Signing & Capabilities**,
   select your development team and adjust the bundle identifier if needed.
2. Select your connected iPhone or **My Mac** and press **⌘R**. To check
   playback, generate speech for a short paragraph and tap or click a word
   while listening.

## Build and test

Run these commands from the repository root. The ForcedAlignment package
requires macOS 15 or later for the bundled eSpeak-NG framework.

| Command | Result |
| --- | --- |
| `swift test --package-path Packages/KoroKokoro` | Test Kokoro voice decoding, pronunciation resources and token timings. With `KORO_KOKORO_PACK=$PWD/.tmp/packs/kokoro`, also check the assembled pack. |
| `swift test --package-path Packages/BookImport` | Test the EPUB importer, the chapter document and the text projection. |
| `swift test --package-path Packages/KoroModels` | Test model manifests, downloading, verification and installation. |
| `swift test --package-path Packages/ForcedAlignment` | Run the speech alignment package tests on the Mac. |
| `swift test --package-path Packages/KoroAlignment` | Run the tests of audio conversion, transcripts and book alignment. |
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

## eSpeak-NG

Alignment uses `ESpeakNG.xcframework`, which Swift Package Manager downloads from
[its own release](https://github.com/ghotriw/koro/releases/tag/espeak-ng-1.52.0-3a04c042-koro.2) and checks by the checksum in
`Packages/ForcedAlignment/Package.swift`. [Tools/ESpeakNG/build.sh](../Tools/ESpeakNG/build.sh) builds it
from a pinned eSpeak-NG commit. It needs CMake (`brew install cmake`).

To change it:

1. Change the pin in the script and run it. The result is in `.tmp/espeak-ng/`. Change the fixed file date in
   the script too: Xcode does not replace a framework whose files keep their dates. Compare speech and word
   events with the previous framework, because they decide the word timings of aligned audio.
2. Publish `ESpeakNG.xcframework.zip` and `ESpeakNG-source.tar.gz` together in a new **prerelease** with a tag
   such as `espeak-ng-1.52.0-3a04c042-koro.2`. A tag that starts with `v` would release Koro, and the latest
   release must stay the app's. Never replace the files of a published release.
3. Put the new URL and checksum in `Package.swift`, and update [the notices](../THIRD_PARTY_NOTICES.md).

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
  eSpeak-NG with the script that built its framework, which are in [its release](https://github.com/ghotriw/koro/releases/tag/espeak-ng-1.52.0-3a04c042-koro.2);
- link to that source in the release notes.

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
- [ForcedAlignment](../Packages/ForcedAlignment/README.md) finds when each word of a text is said in a
  recording. It is a library of its own and knows nothing of Koro.
- [KoroAlignment](../Packages/KoroAlignment/README.md) converts audio, reads Koro's Markdown and aligns books with
  ForcedAlignment. The app and the [iOS benchmark](../experiments/swift-espeak-dtw/Tools/iOSBenchmark/) share it.
