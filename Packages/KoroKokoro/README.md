# KoroKokoro

The app passes its Misaki tokens, Kokoro vocabulary and voice table to CoreMLVoice.
It streams PCM and word times into the chapter writer. The duration
model accepts 128 tokens including BOS and EOS. TextChunk prefers sentence
boundaries and splits again at word boundaries when needed.

Sources/KokoroPipeline, hnsf_weights.json and the full profile file list come
from [kokoro-coreml at 6b3bbac](https://github.com/mattmireles/kokoro-coreml/tree/6b3bbac077831ff7d4dd68a472c05dd2653237f7)
under [Apache 2.0](LICENSE-KokoroPipeline). Only the low-level target is
vendored because the upstream package pulls a different MisakiSwift fork
and a separate binary tokenizer. Koro adds an oversized-duration guard to
KokoroSynthesisExecutor and a per-instance hybrid switch to KokoroPipeline.
The model profile omits upstream voices and G2P assets. The pinned model
revision in setup_assets.sh identifies the compiled cache.

A chapter owns the pipeline. Models load on demand and the pipeline retains
one hybrid generator at a time. A hybrid error disables it for the rest of
the process. On iOS Koro also checks application state between text chunks.
This does not guarantee background execution or interrupt an in-flight call.

Koro links only the MisakiCoreAIFallback product of MisakiKit at revision
45172b9. This includes the core dictionary target. The four BART bundles
in Models/BART were exported from MisakiSwift 1.0.5 with the encoder and
decoder exporter in `coreai-tts-spike` at 8fab119
(`experiments/coreai-tts/python/export_bart.py`). They run on CPU for
out-of-dictionary words. The app calls Misaki off the main thread.
