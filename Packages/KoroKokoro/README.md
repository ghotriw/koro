# KoroKokoro

The app passes its Misaki tokens, a voice table and an installed model pack to
CoreMLVoice. It streams PCM and word times into the chapter writer. The pinned profile accepts 128 tokens including BOS and EOS. With the optional
t256 pair, TextChunk allows 254 phoneme scalars plus BOS and EOS. Short inputs
still use t128. TextChunk prefers sentence boundaries and splits again at word
boundaries when needed.

## Model pack

See the [model publishing guide](../../Tools/ModelPublishing/README.md) for
preparation, testing and release commands.

The app downloads a folder containing:

- `coreml/`: the Core ML models, the hybrid plan and `revision.txt`;
- `voices/<name>.bin`: raw little-endian float32 510×256, 522,240 bytes each;
- `kokoro-vocab.json` and `hnsf_weights.json`.

Its sources live in `ModelPacks/kokoro/`. The voices and both JSON files come
from the same pinned revision as the models; `pack-extra-files.txt` lists them.
Compiled models are cached in `Caches/Koro/Models/kokoro/<pack revision>`.

## Model set

`./models.sh prepare kokoro` downloads the pinned kokoro-coreml profile, then
`Tools/ModelPublishing/Kokoro/merge_models.py` merges the bucketed stages into multifunction
packages that store the weights once: decoder-pre (321 -> 65 MiB), the
native-sin and polynomial folded generators (about 45 MiB each after merging, `kokoro.fold.halo` metadata copied
because the merge drops it) and the hybrid row counts (227 -> 38 MiB, functions
prefixed `r{rows}_`). iPhones with A17 Pro or newer prefer native `sin` when
the hybrid generator is unavailable. Other devices prefer polynomial.
The loaders use a merged package when the separate ones are absent. Setup
compiles each merged package, checks its functions and keeps the originals under
`.tmp/kokoro/`. Result: 320 MiB, before the t256 pair.

Checked on a Mac (M-series, release), each model set in its own process with
`ModelSetRenderTests` (now `KORO_RENDER_PACK`, see the test): folded audio is
bit-identical on the 7, 10, 15 and 30 s buckets; hybrid audio differs from the
separate packages by 46.5-48.4 dB SNR, the same as the separate packages differ
from themselves between runs. Warm times match. The first call after a cold
cache takes about 4 s longer (15.5 against 11 s on 7 s). Not checked: the 3 s
bucket, an iPhone, and one process that loads both a merged and a separate
hybrid set (that fails to load the separate one; the app loads one set).

### t256 duration

The pinned profile has no t256 duration pair. `Tools/ModelPublishing/Kokoro/export_t256.sh`
exports it from kokoro-coreml at 6b3bbac and `hexgrad/Kokoro-82M` into
`ModelPacks/kokoro/coreml/`. Only publishing a pack needs it. The export is not
byte-for-byte repeatable: the published pair is the reference. The pair adds
37.47 MiB, and setup keeps it when it installs a new model revision.

## Pipeline

Sources/KokoroPipeline, hn-NSF weights and the full profile file list come
from [kokoro-coreml at 6b3bbac](https://github.com/mattmireles/kokoro-coreml/tree/6b3bbac077831ff7d4dd68a472c05dd2653237f7)
under [Apache 2.0](LICENSE-KokoroPipeline). Only the low-level target is
vendored because the upstream package pulls a different MisakiSwift fork
and a separate binary tokenizer. Koro adds an oversized-duration guard to
KokoroSynthesisExecutor and a per-instance hybrid switch to KokoroPipeline.
The model profile omits upstream voices and G2P assets. The pinned model
revision is set in `Tools/ModelPublishing/Kokoro/prepare.sh`.

The speech engine retains one voice and its pipeline until the voice or
engine changes or the idle timer unloads it. Models load on demand. The
hybrid generator masks unused frames, so shorter clips reuse the current
generator. A longer clip can replace it with a larger one. The 3-second
bucket still uses the folded path. A hybrid error disables the hybrid for
the rest of the process. On iOS Koro checks application state between chunks.
This does not guarantee background execution or interrupt an in-flight call.

Filter Console by subsystem `com.koro.tts` with info messages enabled to
compare model compilation, hybrid loading and per-clip synthesis times.

Koro links the MisakiCoreAIFallback product of MisakiKit 1.3.0 or a later
1.3.x release. This includes the core dictionary target. Both iOS and macOS
use the bundled English tagger for Kokoro, so pronunciation does not require
system language assets. The four BART bundles
in `BART/` were exported from MisakiSwift 1.0.5 with the encoder and
decoder exporter in `coreai-tts-spike` at 8fab119
(`experiments/coreai-tts/python/export_bart.py`). They run on CPU for
out-of-dictionary words. The app calls Misaki off the main thread.
