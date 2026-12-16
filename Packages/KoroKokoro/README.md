# KoroKokoro

The app passes its Misaki tokens, Kokoro vocabulary and voice table to CoreMLVoice.
It streams PCM and word times into the chapter writer. The pinned profile accepts 128 tokens including BOS and EOS. With the optional
t256 pair, TextChunk allows 254 phoneme scalars plus BOS and EOS. Short inputs
still use t128. TextChunk prefers sentence boundaries and splits again at word
boundaries when needed.

## Local t256 and multifunction setup

After setup, use the upstream checkout at 6b3bbac with its export dependencies.
Set KOKORO_REPO to that checkout and WEIGHTS to the hexgrad/Kokoro-82M
directory containing the PyTorch checkpoint and matching config. Run from
the Koro root.

```sh
models=Packages/KoroKokoro/Sources/KoroKokoro/Models/coreml
python3 "$KOKORO_REPO/scripts/export_duration_ane.py" \
    --weights "$WEIGHTS/kokoro-v1_0.pth" --config "$WEIGHTS/config.json" \
    --tokens 256 --out .tmp/k256/duration
cp -R .tmp/k256/duration/kokoro_duration_*_t256.mlpackage "$models/"
python3 "$KOKORO_REPO/scripts/build_multifunction_packages.py" \
    --models-dir "$models" --out .tmp/k256/multi
KORO_DECODER_PRE=.tmp/k256/multi/kokoro_decoder_pre_multifunction.mlpackage bash setup_assets.sh
```

The merge script skips split duration and F0Ntrain. Setup compiles the merged
decoder for validation, checks that it covers all five buckets and moves the
separate packages to a backup under `.tmp/kokoro/`. Rerunning setup keeps
this profile. After a model revision change, rebuild the optional packages.
The merged decoder saves 256.32 MiB and the t256 pair adds 37.47 MiB.
Together they reduce model files from 1102.64 to 883.79 MiB before compilation.

## Pipeline

Sources/KokoroPipeline, hnsf_weights.json and the full profile file list come
from [kokoro-coreml at 6b3bbac](https://github.com/mattmireles/kokoro-coreml/tree/6b3bbac077831ff7d4dd68a472c05dd2653237f7)
under [Apache 2.0](LICENSE-KokoroPipeline). Only the low-level target is
vendored because the upstream package pulls a different MisakiSwift fork
and a separate binary tokenizer. Koro adds an oversized-duration guard to
KokoroSynthesisExecutor and a per-instance hybrid switch to KokoroPipeline.
The model profile omits upstream voices and G2P assets. The pinned model
revision in setup_assets.sh identifies the compiled cache.

The speech engine retains one voice and its pipeline until the voice or
engine changes or the idle timer unloads it. Models load on demand. The
hybrid generator masks unused frames, so shorter clips reuse the current
generator. A longer clip can replace it with a larger one. The 3-second
bucket still uses the folded path. A hybrid error disables the hybrid for
the rest of the process. On iOS Koro checks application state between chunks.
This does not guarantee background execution or interrupt an in-flight call.

Filter Console by subsystem `com.koro.tts` with info messages enabled to
compare model compilation, hybrid loading and per-clip synthesis times.

Koro links only the MisakiCoreAIFallback product of MisakiKit at revision
45172b9. This includes the core dictionary target. The four BART bundles
in Models/BART were exported from MisakiSwift 1.0.5 with the encoder and
decoder exporter in `coreai-tts-spike` at 8fab119
(`experiments/coreai-tts/python/export_bart.py`). They run on CPU for
out-of-dictionary words. The app calls Misaki off the main thread.
