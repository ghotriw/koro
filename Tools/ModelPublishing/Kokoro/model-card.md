---
license: apache-2.0
base_model: hexgrad/Kokoro-82M
library_name: coreml
pipeline_tag: text-to-speech
language:
  - en
tags:
  - coreml
  - kokoro
---

# Kokoro Core ML for Koro

The Kokoro models the [Koro](https://github.com/ghotriw/koro) app downloads for
on-device English speech. The app pins one commit of this repository and checks
every file by its sha256.

## Origin

- Model and voices: [hexgrad/Kokoro-82M](https://huggingface.co/hexgrad/Kokoro-82M), Apache-2.0.
- Core ML conversion, voices, vocabulary and hn-NSF weights:
  [mattmireles/kokoro-coreml](https://huggingface.co/mattmireles/kokoro-coreml) at revision
  `034f7741bf938fd6b4b9c75c22bc72cd795f908a`, Apache-2.0.

## Changes

- The bucketed decoder-pre, native-sin and polynomial folded generators, and hybrid
  generator are merged into multifunction packages that store shared weights once
  per package. Both folded variants cover 3, 7, 10, 15 and 30 seconds.
- The t256 duration pair (`coreml/kokoro_duration_*_t256.mlpackage`) is exported from
  `hexgrad/Kokoro-82M` with `export_duration_ane.py --tokens 256` of
  [mattmireles/kokoro-coreml](https://github.com/mattmireles/kokoro-coreml) at commit `6b3bbac`.

## Layout

- `coreml/`: the Core ML models, `hybrid/plan.json`, `hybrid/adain.bin` and `revision.txt`.
- `voices/<name>.bin`: 28 English voices, raw little-endian float32 510×256.
- `kokoro-vocab.json`: the phoneme vocabulary.
- `hnsf_weights.json`: the hn-NSF linear weights.

## License

The models, voices and vocabulary are licensed under the Apache License 2.0. The text is in [LICENSE](LICENSE).
