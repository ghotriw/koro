#!/bin/bash
# Export the t256 duration pair, which the pinned kokoro-coreml profile does not ship.
# Only whoever publishes the model pack needs this. The published pair is the reference:
# a new export is not expected to match it byte for byte.
set -euo pipefail
cd "$(dirname "$0")/../../.."

SOURCE_REVISION=6b3bbac077831ff7d4dd68a472c05dd2653237f7       # mattmireles/kokoro-coreml
MODEL_REVISION=f3ff3571791e39611d31c381e3a41a3af07b4987        # hexgrad/Kokoro-82M
SRC=.tmp/kokoro-coreml-6b3bbac
VENV=.tmp/kokoro-t256-venv
WEIGHTS=.tmp/kokoro-82m
OUT=.tmp/kokoro-t256
DEST=ModelPacks/kokoro/coreml

[ -d "$DEST" ] || { echo "Run ./models.sh prepare kokoro first."; exit 1; }

if [ ! -d "$SRC/.git" ]; then
    git init -q "$SRC"
    git -C "$SRC" fetch -q --depth 1 https://github.com/mattmireles/kokoro-coreml "$SOURCE_REVISION"
    git -C "$SRC" -c advice.detachedHead=false checkout -q "$SOURCE_REVISION"
fi

if [ ! -f "$VENV/.ready" ]; then
    PYTHON=$(command -v python3.12 || command -v python3.11) || { echo "Needs Python 3.11 or 3.12."; exit 1; }
    "$PYTHON" -m venv "$VENV"
    # requirements-export.txt at the source revision, with the unpinned packages fixed from its uv.lock.
    "$VENV/bin/pip" install -q torch==2.5.0 torchaudio==2.5.0 coremltools==8.3.0 numpy==1.26.4 \
        transformers==4.44.2 huggingface_hub==0.28.1 loguru==0.7.3 'misaki[en]==0.9.4'
    touch "$VENV/.ready"
fi

mkdir -p "$WEIGHTS"
for file in kokoro-v1_0.pth config.json; do
    [ -f "$WEIGHTS/$file" ] && continue
    curl -fL --retry 3 "https://huggingface.co/hexgrad/Kokoro-82M/resolve/$MODEL_REVISION/$file" -o "$WEIGHTS/$file.part"
    mv "$WEIGHTS/$file.part" "$WEIGHTS/$file"
done

rm -rf "$OUT"
"$VENV/bin/python" "$SRC/scripts/export_duration_ane.py" \
    --weights "$WEIGHTS/kokoro-v1_0.pth" --config "$WEIGHTS/config.json" --tokens 256 --out "$OUT"

pair=(kokoro_duration_ane_front_t256.mlpackage kokoro_duration_back_t256.mlpackage)
mkdir -p "$OUT/compiled"
for name in "${pair[@]}"; do
    xcrun coremlcompiler compile "$OUT/$name" "$OUT/compiled" >/dev/null
done
# Keep the pair being replaced: it may be the published one.
previous=$(mktemp -d .tmp/kokoro-t256-previous.XXXXXX)
for name in "${pair[@]}"; do
    [ -d "$DEST/$name" ] && mv "$DEST/$name" "$previous/$name"
    cp -R "$OUT/$name" "$DEST/$name"
done
echo "Exported the t256 pair to $DEST (previous pair, if any, in $previous)."
