# KoroKokoro

The app passes its Misaki tokens, Kokoro vocabulary and voice table to CoreMLVoice.
It streams PCM and word times into the chapter writer. The pinned profile accepts 128 tokens including BOS and EOS. With the optional
t256 pair, TextChunk allows 254 phoneme scalars plus BOS and EOS. Short inputs
still use t128. TextChunk prefers sentence boundaries and splits again at word
boundaries when needed.

## Model set

`setup_assets.sh` downloads the pinned kokoro-coreml profile, then
`scripts/merge_kokoro_models.py` merges the bucketed stages into multifunction
packages that store the weights once: decoder-pre (321 -> 65 MiB), the
polynomial folded generators (214 -> 45 MiB, `kokoro.fold.halo` metadata copied
because the merge drops it) and the hybrid row counts (227 -> 38 MiB, functions
prefixed `r{rows}_`). The native-`sin` `kokoro_generator_fold_{N}s` set is
removed: only A17 Pro and newer prefer it, and they fall back to the polynomial
one. The loaders use a merged package when the separate ones are absent. Setup
compiles each merged package, checks its functions and keeps the originals under
`.tmp/kokoro/`. Result: 313 MiB instead of 884.

Checked on a Mac (M-series, release), each model set in its own process with
`ModelSetRenderTests` (`KORO_RENDER_MODELS`, see the test): folded audio is
bit-identical on the 7, 10, 15 and 30 s buckets; hybrid audio differs from the
separate packages by 46.5-48.4 dB SNR, the same as the separate packages differ
from themselves between runs. Warm times match. The first call after a cold
cache takes about 4 s longer (15.5 against 11 s on 7 s). Not checked: the 3 s
bucket, an iPhone, and one process that loads both a merged and a separate
hybrid set (that fails to load the separate one; the app loads one set).

### Local t256 duration

Setup does not install the t256 duration pair. To add it, use the upstream
checkout at 6b3bbac with its export dependencies. Set KOKORO_REPO to that
checkout and WEIGHTS to the hexgrad/Kokoro-82M directory containing the PyTorch
checkpoint and matching config. Run from the Koro root.

```sh
models=Packages/KoroKokoro/Sources/KoroKokoro/Models/coreml
python3 "$KOKORO_REPO/scripts/export_duration_ane.py" \
    --weights "$WEIGHTS/kokoro-v1_0.pth" --config "$WEIGHTS/config.json" \
    --tokens 256 --out .tmp/k256/duration
cp -R .tmp/k256/duration/kokoro_duration_*_t256.mlpackage "$models/"
```

The t256 pair adds 37.47 MiB. Setup keeps it, but a new model revision replaces
the whole folder, so export it again after one.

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

Koro links the MisakiCoreAIFallback product of MisakiKit 1.1.0 or a later
1.1.x release. This includes the core dictionary target. Both iOS and macOS
use the bundled English tagger for Kokoro, so pronunciation does not require
system language assets. The four BART bundles
in Models/BART were exported from MisakiSwift 1.0.5 with the encoder and
decoder exporter in `coreai-tts-spike` at 8fab119
(`experiments/coreai-tts/python/export_bart.py`). They run on CPU for
out-of-dictionary words. The app calls Misaki off the main thread.
