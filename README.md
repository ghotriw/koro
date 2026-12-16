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

The Kokoro models and voices are not in the app. It downloads them from
[ghotriw/koro-kokoro-coreml](https://huggingface.co/ghotriw/koro-kokoro-coreml)
when you choose Kokoro: tap **Download** under the voice list or in
**Settings → Speech Models**, where you can also delete them. Downloads can be
resumed, continue in the background on iOS, and every file is checked by sha256.
The IPA is about 136 MB.

1. From the repository root, initialize the pinned eSpeak-NG dependency and
   prepare the speech models before opening Xcode. The script exports the Phonon
   bundle, which the app includes and which needs [Rust](https://rustup.rs) and a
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

The repository includes the US and GB pronunciation models. The Koro scheme
needs no launch arguments.

The same script also fetches the Kokoro pack sources into `ModelPacks/kokoro/`
(Python 3 and curl; verified files are reused). They are needed only to publish
the models or to run the pack tests, not to build the app.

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

## Publishing the Kokoro models

The app pins one commit of the model repository in
`Koro/ModelManifests/kokoro.modelpack.json`, which the publish script writes.

```sh
bash setup_assets.sh                  # pinned models, voices, vocabulary and hn-NSF weights
bash scripts/export_kokoro_t256.sh    # the t256 duration pair; skip if ModelPacks/ already has the published one
bash scripts/assemble_kokoro_pack.sh  # exactly the pack's files, in .tmp/packs/kokoro
bash scripts/publish_model.sh kokoro .tmp/packs/kokoro ghotriw/koro-kokoro-coreml
```

Setup merges the bucketed decoder-pre and generator models into multifunction
packages with `scripts/merge_kokoro_models.py` (320 MiB before t256, including
both native-sin and polynomial generators). It creates
`.tmp/coremltools` with coremltools 8.3, which needs Python 3.10-3.12
(Homebrew `python@3.12`); without one it keeps the separate models.
`KORO_KOKORO_MERGE=0` skips the merge. Publishing needs the `hf` CLI with write
access. Commit the new manifest.

In a Mac Debug build, `KORO_MODEL_KOKORO_DIR` loads Kokoro from a local pack
folder instead. The folder must be inside the app's sandbox container.

## Build and test

Run these commands from the repository root. The SpeechAlignment package
requires macOS 15 or later for the bundled eSpeak-NG framework.

| Command | Result |
| --- | --- |
| `swift test --package-path Packages/KoroKokoro` | Test Kokoro voice decoding, pronunciation resources and token timings. With `KORO_KOKORO_PACK=$PWD/.tmp/packs/kokoro`, also check the assembled pack. |
| `swift test --package-path Packages/KoroModels` | Test model manifests, downloading, verification and installation. |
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
- [KoroModels](Packages/KoroModels/) downloads, verifies and removes model packs.
- [SpeechAlignment](Packages/SpeechAlignment/README.md) handles audio preparation,
  transcript mapping and word timing. The app and the
  [iOS benchmark](experiments/swift-espeak-dtw/Tools/iOSBenchmark/) share its runtime.

## License and distribution

Koro is licensed under MIT. The alignment runtime includes GPL-3.0-licensed
eSpeak-NG. The downloaded Kokoro models and voices are Apache-2.0, from
[hexgrad/Kokoro-82M](https://huggingface.co/hexgrad/Kokoro-82M) and
[mattmireles/kokoro-coreml](https://huggingface.co/mattmireles/kokoro-coreml).
Phonon 40m is licensed under
[CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/), which forbids
commercial use. Its voices are Apache-2.0. Distribution review is pending. Read the
[third-party notices](Packages/SpeechAlignment/THIRD_PARTY_NOTICES.md) before shipping a build.
