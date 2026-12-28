---
license: cc-by-nc-4.0
base_model: gradium/phonon-40m-en
library_name: gguf
pipeline_tag: text-to-speech
language:
  - en
tags:
  - gguf
  - phonon
---

# Phonon 40m English, for the CPU, for Koro

The Phonon models the [Koro](https://github.com/ghotriw/koro) app downloads on Android for
on-device English speech with word timestamps. The app pins one commit of this
repository and checks every file by its SHA-256.

These are the q8 weights of [gradium/phonon-40m-en](https://huggingface.co/gradium/phonon-40m-en)
by [Gradium](https://huggingface.co/gradium). Phonon builds on
[Pocket TTS](https://github.com/kyutai-labs/pocket-tts) and the Mimi codec, developed by Kyutai.
It is not an official Gradium release. The same model for Apple systems is
[koro-phonon-40m-en-coreml](https://huggingface.co/ghotriw/koro-phonon-40m-en-coreml).

## Origin

- Model and tokenizer: [gradium/phonon-40m-en](https://huggingface.co/gradium/phonon-40m-en)
  at revision `7f272ab628805f627d4551034d9b7be3555723e9`, CC BY-NC 4.0.
- Voices: the 25 English narrator voices (en-us, en-gb) of
  [gradium/phonon-voices](https://huggingface.co/gradium/phonon-voices) at revision
  `a0637bef1714e5a42545a52932fedd71ed9ed522`, Apache-2.0.

## Changes

- `config.json` has one more line, `alignment`. It names the attention head from which the runtime,
  [ghotriw/xn-ptts](https://github.com/ghotriw/xn-ptts), derives word timestamps, and their shift.
  These are the values `ptts` publishes for this checkpoint.
- The voices are brought from the latents of the catalog into the embeddings this checkpoint is
  conditioned on, by the `export_coreml` example of `ptts` from
  [ghotriw/xn-ptts](https://github.com/ghotriw/xn-ptts) at tag `v0.9.0-koro.1`. They are the files of
  [koro-phonon-40m-en-coreml](https://huggingface.co/ghotriw/koro-phonon-40m-en-coreml).
- Each voice file is named after its voice, such as `voices/Zoey.safetensors`.
- `model.q8.gguf` and `tokenizer.json` are unchanged.

## Layout

- `config.json`, `tokenizer.json`: the configuration and the tokenizer.
- `model.q8.gguf`: the weights.
- `voices/<name>.safetensors`: 25 English narrator voices.

## License

The weights, configuration and tokenizer are Gradium's, released under
[CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/), which does not allow
commercial use. This pack is shared under the same license. The text is in [LICENSE](LICENSE).

The voices in `voices/` are Gradium's, released under the Apache License 2.0. The text is in
[LICENSE-voices](LICENSE-voices).
