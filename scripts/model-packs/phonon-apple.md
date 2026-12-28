---
license: cc-by-nc-4.0
base_model: gradium/phonon-40m-en
library_name: coreml
pipeline_tag: text-to-speech
language:
  - en
tags:
  - coreml
  - phonon
---

# Phonon 40m English, Core ML for Koro

The Phonon models the [Koro](https://github.com/ghotriw/koro) app downloads for
on-device English speech with word timestamps. The app pins one commit of this
repository and checks every file by its SHA-256.

This is a Core ML export of [gradium/phonon-40m-en](https://huggingface.co/gradium/phonon-40m-en)
by [Gradium](https://huggingface.co/gradium). Phonon builds on
[Pocket TTS](https://github.com/kyutai-labs/pocket-tts) and the Mimi codec, developed by Kyutai.
It is not an official Gradium release.

## Origin

- Model and tokenizer: [gradium/phonon-40m-en](https://huggingface.co/gradium/phonon-40m-en)
  at revision `7f272ab628805f627d4551034d9b7be3555723e9`, CC BY-NC 4.0.
- Voices: the 25 English narrator voices (en-us, en-gb) of
  [gradium/phonon-voices](https://huggingface.co/gradium/phonon-voices) at revision
  `a0637bef1714e5a42545a52932fedd71ed9ed522`, Apache-2.0.
- Exporter: the `export_coreml` example of `ptts` from
  [ghotriw/xn-ptts](https://github.com/ghotriw/xn-ptts) at tag `v0.9.0-koro.2`, a fork of
  [gradium-ai/xn-ptts](https://github.com/gradium-ai/xn-ptts) (MIT OR Apache-2.0).

## Changes

- The checkpoint is converted to Core ML packages for the PhononTTS Swift runtime:
  the flow model with a 1200-frame context (`flow-c1200.mlpackage`) and the Mimi decoder
  (`mimi-c266.mlpackage`). Other tensors are in `host.safetensors`.
- The flow model also outputs the attention of layer 6, head 0, from which the runtime
  derives word timestamps, shifted by 0.225 s (`alignment` in `bundle.json`). These are
  the values `ptts` publishes for this checkpoint.
- The speaking rate is an input (`duration_delta` in `bundle.json`).
- Each voice file is named after its voice, such as `voices/Zoey.safetensors`.

## Layout

- `bundle.json`: the export settings, the voice names and every file with its size and SHA-256.
- `flow-c1200.mlpackage`, `mimi-c266.mlpackage`: the Core ML models.
- `host.safetensors`, `tokenizer.json`: tensors the runtime uses outside Core ML, and the tokenizer.
- `voices/<name>.safetensors`: 25 English narrator voices.

## License

The weights and tokenizer are Gradium's, released under
[CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/), which does not allow
commercial use. This export is shared under the same license. The text is in [LICENSE](LICENSE).

The voices in `voices/` are Gradium's, released under the Apache License 2.0. The text is in
[LICENSE-voices](LICENSE-voices).

## Responsible use

As Gradium asks: do not use Phonon to impersonate a real person, to deceive listeners about
who is speaking, or to clone a voice without the speaker's consent. Tell listeners when speech
is synthetic where that matters to them.
