# Third-party notices

Koro's own code is licensed under the [Apache License 2.0](LICENSE). This file lists the work of
others that Koro contains, links or downloads. The full license texts are in [LICENSES](LICENSES/).

Release builds link eSpeak-NG, so each build as a whole is distributed under the
[GNU General Public License v3.0](LICENSES/GPL-3.0.txt). Each component retains its original
license. Speech models and voices are downloaded separately and are subject to their own license
terms.

## In the app

| Component | Version | License |
| --- | --- | --- |
| [eSpeak-NG](https://github.com/espeak-ng/espeak-ng), through [eSpeakNGSwift](https://github.com/mlalma/eSpeakNGSwift) | 1.52.0, eSpeakNGSwift 1.0.1 | [GPL-3.0-or-later](LICENSES/GPL-3.0.txt), with parts under [BSD-2-Clause](LICENSES/eSpeak-NG-BSD-2-Clause.txt) and the [Unicode license](LICENSES/eSpeak-NG-Unicode.txt) |
| [MisakiKit](https://github.com/ghotriw/MisakiKit), based on [MisakiSwift](https://github.com/mlalma/MisakiSwift) and [Misaki](https://github.com/hexgrad/misaki) | 1.2.1 | [Apache-2.0](LICENSES/Apache-2.0.txt) |
| [English part-of-speech tagger](https://github.com/sloria/textblob-aptagger) from NLTK data, in MisakiKit. Copyright 2013 Matthew Honnibal | `averaged_perceptron_tagger_eng` | [MIT](LICENSES/averaged-perceptron-tagger-MIT.txt) |
| BART pronunciation models for [US](https://huggingface.co/PeterReid/graphemes_to_phonemes_en_us) and [GB](https://huggingface.co/PeterReid/graphemes_to_phonemes_en_gb) English by PeterReid, converted to Core AI for Koro | From MisakiSwift 1.0.5 | [Apache-2.0](LICENSES/Apache-2.0.txt) |
| [kokoro-coreml](https://github.com/mattmireles/kokoro-coreml) by mattmireles, the source of `Packages/KoroKokoro/Sources/KokoroPipeline` | `6b3bbac` | [Apache-2.0](Packages/KoroKokoro/LICENSE-KokoroPipeline). Changed files say so at the top |
| [PhononTTS and PhononCore](https://github.com/ghotriw/xn-ptts), a fork of [gradium-ai/xn-ptts](https://github.com/gradium-ai/xn-ptts) | 0.10.0-koro.3 | [MIT](LICENSES/xn-ptts-MIT.txt) or [Apache-2.0](LICENSES/Apache-2.0.txt) |
| Rust libraries linked into PhononCore | [List](LICENSES/PhononCore-Rust.txt) | MIT, Apache-2.0, Zlib, Unicode-3.0 and BSD, as listed |
| [ZIPFoundation](https://github.com/weichsel/ZIPFoundation) by Thomas Zoechling | 0.9.20 | [MIT](LICENSES/ZIPFoundation-MIT.txt) |
| `DownloadSpeedMeter` in `Packages/KoroModels`, adapted from SayIt. Copyright 2026 Say It contributors | | [MIT](LICENSES/SayIt-MIT.txt) |

The eSpeak-NG version is the one the prebuilt framework reports. eSpeakNGSwift contains neither the
eSpeak-NG source nor its build script, so the exact source of that framework is not confirmed.

### Origin of converted and copied files

- **BART models.** The source weights are `model.safetensors` of
  [graphemes_to_phonemes_en_us](https://huggingface.co/PeterReid/graphemes_to_phonemes_en_us/tree/a5631b285d18d59483c32c0c3379cb9fac924f4b)
  at `a5631b2` (SHA-256 `dc4a02e62d4fcb4bb4097ecf00db89b8e1a12a549a52ab6adfbba220b80a55c5`) and
  [graphemes_to_phonemes_en_gb](https://huggingface.co/PeterReid/graphemes_to_phonemes_en_gb/tree/d8357d5067fa26a5c34134d6bbcf4bbf000c0ac8)
  at `d8357d5` (SHA-256 `4994f474bb6f4584076a4e98189caaec11aa3f773a0d82d5bc263a03dd07e703`).
  MisakiKit 1.2.1 carries the same bytes as `us_bart.safetensors` and `gb_bart.safetensors`.
  [The KoroKokoro README](Packages/KoroKokoro/README.md#pipeline) describes the export to Core AI.
- **Part-of-speech tagger.** The source is `averaged_perceptron_tagger_eng.weights.json` of NLTK data
  (SHA-256 `789e8e35f6fac656d9b7eccea29ba4e8a137cbb5b525dd31f39e4291a9e80832`), packed by
  `Tools/POS/pack_weights.py` of MisakiKit.
- **KokoroPipeline.** Copied from
  [kokoro-coreml at 6b3bbac](https://github.com/mattmireles/kokoro-coreml/tree/6b3bbac077831ff7d4dd68a472c05dd2653237f7).
- **DownloadSpeedMeter.** Adapted from `Sources/SayItCore/Models/DownloadSpeedMeter.swift` of
  [SayIt at 9dfa9cf](https://github.com/callebtc/sayit/tree/9dfa9cfab9c65f0f0e280c2a57b5a842d721a97e).

## Downloaded by the app

These files are not in this repository or in the app. The app downloads them when the user chooses
an engine.

| Component | Source | License |
| --- | --- | --- |
| [Kokoro models and voices](https://huggingface.co/ghotriw/koro-kokoro-coreml) | [hexgrad/Kokoro-82M](https://huggingface.co/hexgrad/Kokoro-82M), converted by [mattmireles/kokoro-coreml](https://huggingface.co/mattmireles/kokoro-coreml) | [Apache-2.0](LICENSES/Apache-2.0.txt) |
| [Phonon models](https://huggingface.co/ghotriw/koro-phonon-40m-en-coreml) | [gradium/phonon-40m-en](https://huggingface.co/gradium/phonon-40m-en) by Gradium, exported to Core ML | [CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/): no commercial use |
| Phonon voices, in the same download | [gradium/phonon-voices](https://huggingface.co/gradium/phonon-voices) by Gradium | [Apache-2.0](LICENSES/Apache-2.0.txt) |

The model cards in both downloads list the changes made to the original models.
