# Koro

Koro is a reader for iOS and macOS that highlights words as audio plays. Paste text or import
a TXT or Markdown file, then choose how to create the book.

| Mode | What it does |
| --- | --- |
| **Generate** | Generate speech on device with Kokoro and MLX, then align the words to the recording. |
| **Align** | Match the text to an existing audio file, such as an audiobook. |

Tap or click a word to seek to it, select a passage to add a note, or sync your library
between nearby devices over the local network.

![Koro on macOS in dark mode with the current word highlighted in green](docs/screenshot.webp)

## Run on an iPhone or Mac

Use Xcode with the iOS 26 or macOS 26 SDK and Swift 6.2 support. The app requires iOS 26 or later
or macOS 26 or later. A physical iPhone is recommended because MLX can crash at launch in
Simulator.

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

The repository includes the voice data and configuration. If the model download
fails, save [kokoro-v1_0.safetensors](https://huggingface.co/mlx-community/Kokoro-82M-bf16/resolve/main/kokoro-v1_0.safetensors)
in `KokoroAssets/`. The setup script skips existing files, including partial downloads.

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
| `swift test --package-path Packages/SpeechAlignment` | Run the speech alignment package tests on the Mac. |
| `swift test --package-path test/Reader` | Test transcript highlighting, scrolling and note ranges on macOS. |
| `./build.sh ios` | Build an unsigned Release IPA at `dist/Koro.ipa`. Use Xcode for a signed device run. |
| `./build.sh mac` | Build native macOS Release and replace `dist/Koro.app` only after a successful build and copy. |
| `./build.sh all` | Build the iOS IPA first, then the native Mac app. |
| `./run-simulator.sh` | Choose a simulator and build configuration, then build, install and launch Koro. |

### Known platform limitations

- **iOS Simulator** — MLX 0.29.1 can fail during Metal initialization in
  `KoroApp.init()` before the first screen appears, even after a successful build.

## Project layout

- [Koro](Koro/) contains the SwiftUI, UIKit and AppKit interface, SwiftData models,
  playback, speech generation and library sync.
- [SpeechAlignment](Packages/SpeechAlignment/README.md) handles audio preparation,
  transcript mapping and word timing. The app and the
  [iOS benchmark](experiments/swift-espeak-dtw/Tools/iOSBenchmark/) share its runtime.

## License and distribution

Koro is licensed under MIT. The alignment runtime includes GPL-3.0-licensed
eSpeak-NG. Phonon 40m is licensed under
[CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/), which forbids
commercial use. Its voices are Apache-2.0. Distribution review is pending. Read the
[third-party notices](Packages/SpeechAlignment/THIRD_PARTY_NOTICES.md) before shipping a build.

## Experimental Kokoro Core ML backend

MLX remains the default. Complete the normal setup first. To include the
optional models, install the Python dependency and run the download before
building in Xcode.

```sh
python3 -m pip install huggingface_hub
python3 setup_coreml.py
swift test --package-path Packages/KoroKokoro
```

Add `-KoroCoreML YES` to the Koro scheme's Run arguments to try the new
backend. Remove the argument and relaunch to use MLX. The optional models
are copied into the app at build time even if MLX is selected. The first use
of each size may take longer while Core ML compiles it.

The [pipeline](Packages/KoroKokoro/README.md) uses the 3, 7, 10, 15 and
30 second models. The hybrid generator is enabled for eligible sizes.
Set the scheme environment variable `KOKORO_HYBRID_GENERATOR=0` to test
the folded generator. Leave it unset for automatic fallback.
