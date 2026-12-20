#!/bin/bash
# Export the Phonon Core ML bundle into ModelPacks/phonon, the source of the Phonon model pack.
# Nobody publishes this model as Core ML with word timestamps and speaking rate, so it is exported
# from the original sources: the gated gradium/phonon-40m-en checkpoint and the English narrator
# voices of gradium/phonon-voices, with the export tool of the xn-ptts version Koro's Swift package pins.
# Needs Rust (rustup) and a Hugging Face token that has accepted the model's terms
# (HF_TOKEN or `hf auth login`).
set -euo pipefail
cd "$(dirname "$0")/../../.."

PHONON_DIR="ModelPacks/phonon"
PHONON_TAG="v0.9.0-koro.2"                                 # = the ptts package version in Koro.xcodeproj
PHONON_SOURCE="https://github.com/ghotriw/xn-ptts.git"
PHONON_MODEL="hf://gradium/phonon-40m-en@7f272ab628805f627d4551034d9b7be3555723e9"
PHONON_VOICES="https://huggingface.co/gradium/phonon-voices/resolve/a0637bef1714e5a42545a52932fedd71ed9ed522"
PHONON_ALIGNMENT=(--alignment)                             # the head and shift ptts publishes for it
PHONON_VOICE_LOCALES="en-us en-gb"                         # narrators; the catalog's "characters" are roles
PHONON_STAMP="$PHONON_TAG $PHONON_MODEL ${PHONON_ALIGNMENT[*]} $PHONON_VOICE_LOCALES"
PHONON_WORK=".tmp/phonon-export"
PHONON_STAMP_FILE="ModelPacks/phonon.export"

# setup_assets.sh used to export the bundle into the app's folder: carry an export over from there.
OLD_DIR="PhononAssets/phonon-40m-en"
OLD_STAMP_FILE="PhononAssets/.phonon-40m-en.export"
if [ -f "$OLD_DIR/bundle.json" ] && [ ! -e "$PHONON_DIR" ] \
    && [ "$(cat "$OLD_STAMP_FILE" 2>/dev/null)" = "$PHONON_STAMP" ]; then
    mkdir -p ModelPacks && mv "$OLD_DIR" "$PHONON_DIR" && mv "$OLD_STAMP_FILE" "$PHONON_STAMP_FILE"
    echo "Moved the Phonon export to $PHONON_DIR."
fi

if [ -f "$PHONON_DIR/bundle.json" ] && [ "$(cat "$PHONON_STAMP_FILE" 2>/dev/null)" = "$PHONON_STAMP" ]; then
    echo "  ✓ Phonon bundle already exported."
    exit 0
fi
if ! command -v cargo >/dev/null; then
    echo "  ✗ Phonon needs Rust to export its models: install it from https://rustup.rs, then run this again." >&2
    exit 1
fi
if [ -z "${HF_TOKEN:-}" ] && [ ! -f "${HF_HOME:-$HOME/.cache/huggingface}/token" ]; then
    echo "  ✗ Phonon 40m is gated: accept its terms at https://huggingface.co/gradium/phonon-40m-en," >&2
    echo "   then set HF_TOKEN or run \`hf auth login\`, and run this again." >&2
    exit 1
fi

echo "  → Exporting the Phonon bundle (first run builds the export tool, a few minutes)..."
root="$(pwd)"
src="$PHONON_WORK/xn-ptts-$PHONON_TAG"
voices="$PHONON_WORK/voices-en"
out="$PHONON_WORK/bundle"
mkdir -p "$PHONON_WORK"

if [ ! -d "$src" ]; then
    git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$PHONON_TAG" "$PHONON_SOURCE" "$src"
fi

# The catalog's English narrator voices, each saved under its name, which is what the bundle calls it.
rm -rf "$voices" && mkdir -p "$voices"
curl -sfL "$PHONON_VOICES/voices.jsonl" -o "$PHONON_WORK/voices.jsonl"
python3 -I -c '
import json, sys
locales = sys.argv[2].split()
for line in open(sys.argv[1]):
    voice = json.loads(line)
    if voice.get("language") == "en" and voice.get("locale") in locales:
        print(voice["filename"] + "\t" + voice["name"])
' "$PHONON_WORK/voices.jsonl" "$PHONON_VOICE_LOCALES" | while IFS=$'\t' read -r file name; do
    curl -sfL "$PHONON_VOICES/$file" -o "$voices/$name.safetensors"
done
if [ "$(find "$voices" -name '*.safetensors' | wc -l)" -eq 0 ]; then
    echo "  ✗ No Phonon voices were downloaded from the voice catalog." >&2
    exit 1
fi

rm -rf "$out"
(cd "$src" && cargo run --quiet --release -p ptts --example export_coreml --features hub -- \
    "$root/$out" --model "$PHONON_MODEL" --voices "$root/$voices" "${PHONON_ALIGNMENT[@]}")

rm -rf "$PHONON_DIR" && mkdir -p "$(dirname "$PHONON_DIR")" && mv "$out" "$PHONON_DIR"
echo "$PHONON_STAMP" > "$PHONON_STAMP_FILE"
echo "  ✓ Phonon bundle exported to $PHONON_DIR."
