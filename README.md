# Koro

Koro is an ebook reader for iOS and macOS that reads English books aloud. Open an EPUB, a TXT or
Markdown file, or pasted text, and listen from any word: speech is generated on your device as you
go, and each word is highlighted as it is spoken. Already have the audiobook? Koro can align it to
the text.

![Koro on macOS in dark mode with the current word highlighted in green](docs/screenshot.webp)

- **Read** a whole EPUB as one continuous scroll, with its contents, images and footnotes.
- **Listen from any word.** Tap or click a word to play from it. Once a speech model is downloaded, nothing has to be generated in advance.
- **Keep the audio** of a chapter or a whole book, or use your own recording.
- **Add notes** to any passage: select it, then choose **Add to Notes**.
- **Sync** your library between your devices through a folder in iCloud Drive, or export a full backup.

Speech and alignment support English only. You can import and read books in other languages, but
Koro will not pronounce them correctly. EPUB is the only ebook format it imports.

## Install

Release 1.2.0 cannot open EPUB books. Until the next release,
[build Koro from source](docs/development.md#build-from-source) to read them.

Download the latest build from [Releases](https://github.com/ghotriw/koro/releases/latest).

- **Mac** (Apple silicon, macOS 27 or later): `brew install --cask ghotriw/tap/koro`.
  The app is ad-hoc signed and not notarized. The cask removes the quarantine flag.
- **iPhone and iPad** (iOS 27 or later): the IPA is unsigned. Install it with a
  sideloader that signs it with your Apple ID, such as SideStore or AltStore.

## Speech and audio

Koro speaks text without audio as you listen and does not save that speech. To keep audio, choose
how to make it:

| Mode | What it does |
| --- | --- |
| **Generate** | Generate speech on device with Kokoro or Phonon and save word timings. |
| **Align** | Match the text to an existing audio file, such as an audiobook. |

Speech models are not included in the app. Download Kokoro or Phonon under the voice list or in
**Settings → Speech Models**, where you can also delete them.

## Development

See [the development guide](docs/development.md) for building Koro from source, running tests and publishing releases.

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
