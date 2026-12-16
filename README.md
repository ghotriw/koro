# Koro

Koro is a reader for iOS and macOS that highlights words as audio plays. Paste text or import
a TXT or Markdown file, then choose how to create the book.

| Mode | What it does |
| --- | --- |
| **Generate** | Generate speech on device with Kokoro or Phonon and save word timings. |
| **Align** | Match the text to an existing audio file, such as an audiobook. |

Tap or click a word to seek to it, select a passage to add a note, or sync your library
between nearby devices over the local network.

![Koro on macOS in dark mode with the current word highlighted in green](docs/screenshot.webp)

## Run on an iPhone or Mac

Use Xcode 27 or later. Koro requires iOS 27 or macOS 27 for the Core AI
pronunciation fallback. Kokoro synthesizes audio with Core ML.

1. From the repository root, initialize the pinned eSpeak-NG dependency and
   prepare the speech models before opening Xcode. The script downloads Kokoro
   and exports the Phonon bundle, which needs [Rust](https://rustup.rs) and a
   Hugging Face token: accept the terms of
   [gradium/phonon-40m-en](https://huggingface.co/gradium/phonon-40m-en), then
   run `hf auth login` or set `HF_TOKEN`. Without them the script skips Phonon,
   and Koro builds with Kokoro only.

   ```sh
   git submodule update --init Packages/SpeechAlignment/Dependencies/eSpeakNGSwift
   bash setup_assets.sh
   ```

2. Open `Koro.xcodeproj` and select the `Koro` scheme. In **Signing & Capabilities**,
   select your development team and adjust the bundle identifier if needed.
3. Select your connected iPhone or **My Mac** and press **⌘R**. To check
   playback, generate speech for a short paragraph and tap or click a word
   while listening.

The repository includes the Kokoro voices, vocabulary and US and GB pronunciation
models. The setup script uses Python 3 and curl to download the pinned Core ML
models for 3, 7, 10, 15 and 30 seconds. Rerun the same command after an
interrupted download. Verified files are reused. Core ML compiles each model
on first use. The Koro scheme needs no launch arguments.

After the download, setup merges the bucketed decoder-pre and generator models
into multifunction packages with `scripts/merge_kokoro_models.py` (884 -> 313 MiB).
It creates `.tmp/coremltools` with coremltools 8.3, which needs Python 3.10-3.12
(Homebrew `python@3.12`); without one it keeps the separate models.
`KORO_KOKORO_MERGE=0` skips the merge. The originals are kept under `.tmp/kokoro/`.

The Phonon bundle lands in `PhononAssets/phonon-40m-en`. The script exports it with
the `export_coreml` tool of the xn-ptts version the app's Swift package pins, from
the original model and the English voices of
[gradium/phonon-voices](https://huggingface.co/gradium/phonon-voices). The first
run builds that tool and takes a few minutes. Later runs skip the export unless
the pinned version changes.

### Using Koro on Mac

Koro runs natively on macOS. Click a word to play from it. Double-click or
drag to select text, then choose **Add to Notes** from the context menu.
Manual scrolling temporarily pauses automatic scrolling. A selection keeps
it paused until cleared.

The Mac Debug build uses a separate sandbox (`ghotriw.Koro.NativeDebug`).
It does not import your Mac Catalyst library. To run the Release build,
run `./build.sh mac` and open `dist/Koro.app`.

## Build and test

Run these commands from the repository root. The SpeechAlignment package
requires macOS 15 or later for the bundled eSpeak-NG framework.

| Command | Result |
| --- | --- |
| `swift test --package-path Packages/KoroKokoro` | Test Kokoro voice decoding, pronunciation resources and token timings. |
| `swift test --package-path Packages/SpeechAlignment` | Run the speech alignment package tests on the Mac. |
| `swift test --package-path test/Reader` | Test transcript highlighting, scrolling and note ranges on macOS. |
| `xcodebuild test -project Koro.xcodeproj -scheme Koro -destination 'platform=macOS'` | Run the app's `KoroTests` (Swift Testing, hosted in Koro.app) on the Mac. |
| `./build.sh ios` | Build an unsigned Release IPA at `dist/Koro.ipa`. Use Xcode for a signed device run. |
| `./build.sh mac` | Build native macOS Release and replace `dist/Koro.app` only after a successful build and copy. |
| `./build.sh all` | Build the iOS IPA first, then the native Mac app. |
| `./run-simulator.sh` | Choose a simulator and build configuration, then build, install and launch Koro. |

## Project layout

- [Koro](Koro/) contains the SwiftUI, UIKit and AppKit interface, SwiftData models,
  playback, speech generation and library sync.
- [KoroKokoro](Packages/KoroKokoro/README.md) runs the Core ML pipeline with
  [MisakiKit](https://github.com/ghotriw/MisakiKit) 1.1.x and its bundled English part-of-speech model.
- [SpeechAlignment](Packages/SpeechAlignment/README.md) handles audio preparation,
  transcript mapping and word timing. The app and the
  [iOS benchmark](experiments/swift-espeak-dtw/Tools/iOSBenchmark/) share its runtime.

## License and distribution

Koro is licensed under MIT. The alignment runtime includes GPL-3.0-licensed
eSpeak-NG. Phonon 40m is licensed under
[CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/), which forbids
commercial use. Its voices are Apache-2.0. Distribution review is pending. Read the
[third-party notices](Packages/SpeechAlignment/THIRD_PARTY_NOTICES.md) before shipping a build.
