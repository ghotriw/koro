# Koro

Koro is an iOS reader that highlights words as audio plays. Paste text or import
a TXT or Markdown file, then choose how to create the book.

| Mode | What it does |
| --- | --- |
| **Generate** | Generate speech on device with Kokoro and MLX, then align the words to the recording. |
| **Align** | Match the text to an existing audio file, such as an audiobook. |

Tap a word to seek to it, select a passage to add a note, or sync your library
between nearby devices over the local network.

## Run on an iPhone

Use Xcode with the iOS 26 SDK and Swift 6.2 support. The app targets iOS 26.0
or later. A physical iPhone is recommended because MLX can crash at launch in
Simulator.

1. From the repository root, initialize the pinned eSpeak-NG dependency and
   download the speech model before opening Xcode.

   ```sh
   git submodule update --init Packages/SpeechAlignment/Dependencies/eSpeakNGSwift
   bash setup_assets.sh
   ```

2. Open `Koro.xcodeproj` and select the `Koro` scheme. In **Signing & Capabilities**,
   select your development team and adjust the bundle identifier if needed.
3. Select your connected iPhone and press **⌘R**. To check playback, generate
   speech for a short paragraph and tap a word while listening.

The repository includes the voice data and configuration. If the model download
fails, save [kokoro-v1_0.safetensors](https://huggingface.co/mlx-community/Kokoro-82M-bf16/resolve/main/kokoro-v1_0.safetensors)
in `KokoroAssets/`. The setup script skips existing files, including partial downloads.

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
- **Native macOS** — Choose **My Mac** in Xcode with the Debug configuration
  to try the library on macOS 26 or later. Debug uses a separate sandbox
  (`ghotriw.Koro.NativeDebug`).
  Click a word to play from it. Double-click or drag to select text, then
  use **Add to Notes** in the context menu. Manual scrolling pauses automatic
  following for three seconds. A selection keeps it paused until cleared.
  Mac Catalyst is disabled. Existing Catalyst libraries are not migrated by Debug.

## Project layout

- [Koro](Koro/) contains the SwiftUI and UIKit interface, SwiftData models,
  playback, speech generation and library sync.
- [SpeechAlignment](Packages/SpeechAlignment/README.md) handles audio preparation,
  transcript mapping and word timing. The app and the
  [iOS benchmark](experiments/swift-espeak-dtw/Tools/iOSBenchmark/) share its runtime.

## License and distribution

Koro is licensed under MIT. The alignment runtime includes GPL-3.0-licensed
eSpeak-NG. Distribution review is pending. Read the
[third-party notices](Packages/SpeechAlignment/THIRD_PARTY_NOTICES.md) before shipping a build.
