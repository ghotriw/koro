#!/bin/bash

# Assets directory path
ASSETS_DIR="KokoroAssets"
MODEL_FILE="$ASSETS_DIR/kokoro-v1_0.safetensors"
# VOICES_FILE="$ASSETS_DIR/voices.npz"
# CONFIG_FILE="$ASSETS_DIR/config.json"

BASE_URL="https://huggingface.co/mlx-community/Kokoro-82M-bf16/resolve/main"

echo "📦 Checking assets..."

mkdir -p "$ASSETS_DIR"

download_if_missing() {
    local file_path=$1
    local url=$2
    local name=$3

    if [ ! -f "$file_path" ]; then
        echo "⬇️ Downloading $name..."
        curl -L -o "$file_path" "$url"
        if [ $? -eq 0 ]; then
            echo "✅ $name downloaded successfully."
        else
            echo "❌ Failed to download $name."
            return 1
        fi
    else
        echo "✅ $name already exists."
    fi
}

download_if_missing "$MODEL_FILE" "$BASE_URL/kokoro-v1_0.safetensors" "Kokoro model (327MB)"
# download_if_missing "$VOICES_FILE" "$BASE_URL/voices.npz" "Voices (25MB)"
# download_if_missing "$CONFIG_FILE" "$BASE_URL/config.json" "Config"

# Phonon: the app reads a Core ML bundle, which nobody publishes for this model with word
# timestamps and speaking rate. Export it here from the original sources: the gated
# gradium/phonon-40m-en checkpoint and the English voices of gradium/phonon-voices, with the
# export tool of the xn-ptts version Koro's Swift package pins. Needs Rust (rustup) and a
# Hugging Face token that has accepted the model's terms (HF_TOKEN or `hf auth login`).
# Optional: without it the app builds with Kokoro alone, from an empty bundle folder.
PHONON_DIR="PhononAssets/phonon-40m-en"
PHONON_TAG="v0.8.5-koro.1"                                 # = the ptts package version in Koro.xcodeproj
PHONON_SOURCE="https://github.com/ghotriw/xn-ptts.git"
PHONON_MODEL="hf://gradium/phonon-40m-en@7f272ab628805f627d4551034d9b7be3555723e9"
PHONON_VOICES="https://huggingface.co/gradium/phonon-voices/resolve/a0637bef1714e5a42545a52932fedd71ed9ed522"
PHONON_ALIGNMENT=(--alignment --alignment-head L6H0 --alignment-shift 0.226)
PHONON_STAMP="$PHONON_TAG $PHONON_MODEL ${PHONON_ALIGNMENT[*]}"
PHONON_WORK=".tmp/phonon-export"
PHONON_STAMP_FILE="PhononAssets/.phonon-40m-en.export"

export_phonon() (
    # A subshell, so a failing step anywhere in a pipeline fails the export.
    set -o pipefail
    if [ -f "$PHONON_DIR/bundle.json" ] && [ "$(cat "$PHONON_STAMP_FILE" 2>/dev/null)" = "$PHONON_STAMP" ]; then
        echo "✅ Phonon bundle already exported."
        return 0
    fi
    if ! command -v cargo >/dev/null; then
        echo "❌ Phonon needs Rust to export its models: install it from https://rustup.rs, then run this script again."
        return 1
    fi
    if [ -z "$HF_TOKEN" ] && [ ! -f "${HF_HOME:-$HOME/.cache/huggingface}/token" ]; then
        echo "❌ Phonon 40m is gated: accept its terms at https://huggingface.co/gradium/phonon-40m-en,"
        echo "   then set HF_TOKEN or run \`hf auth login\`, and run this script again."
        return 1
    fi

    echo "⬇️ Exporting the Phonon bundle (first run builds the export tool, a few minutes)..."
    local root src voices out
    root="$(pwd)"
    src="$PHONON_WORK/xn-ptts-$PHONON_TAG"
    voices="$PHONON_WORK/voices-en"
    out="$PHONON_WORK/bundle"
    mkdir -p "$PHONON_WORK"

    if [ ! -d "$src" ]; then
        git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$PHONON_TAG" "$PHONON_SOURCE" "$src" || return 1
    fi

    # The catalog's English voices, each saved under its name, which is what the bundle calls it.
    rm -rf "$voices" && mkdir -p "$voices"
    curl -sfL "$PHONON_VOICES/voices.jsonl" -o "$PHONON_WORK/voices.jsonl" || return 1
    python3 -I -c '
import json, sys
for line in open(sys.argv[1]):
    voice = json.loads(line)
    if voice.get("language") == "en":
        print(voice["filename"] + "\t" + voice["name"])
' "$PHONON_WORK/voices.jsonl" | while IFS=$'\t' read -r file name; do
        curl -sfL "$PHONON_VOICES/$file" -o "$voices/$name.safetensors" || exit 1
    done || { echo "❌ Could not download the Phonon voices from the voice catalog."; return 1; }
    if [ "$(find "$voices" -name '*.safetensors' | wc -l)" -eq 0 ]; then
        echo "❌ No Phonon voices were downloaded from the voice catalog."
        return 1
    fi

    rm -rf "$out"
    (cd "$src" && cargo run --quiet --release -p ptts --example export_coreml --features hub -- \
        "$root/$out" --model "$PHONON_MODEL" --voices "$root/$voices" "${PHONON_ALIGNMENT[@]}") || return 1

    rm -rf "$PHONON_DIR" && mkdir -p "$(dirname "$PHONON_DIR")" && mv "$out" "$PHONON_DIR"
    echo "$PHONON_STAMP" > "$PHONON_STAMP_FILE"
    echo "✅ Phonon bundle exported to $PHONON_DIR."
)

# The project copies this folder into the app, so it must exist even when Phonon is skipped.
mkdir -p "$PHONON_DIR"
if ! export_phonon; then
    echo "⚠️ Skipped Phonon: Koro builds with Kokoro only. Fix the step above and run this script again to add it."
fi

echo "🚀 Ready to build Koro!"
