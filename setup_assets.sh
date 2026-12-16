#!/bin/bash

cd "$(dirname "$0")" || exit 1

# Fetch the pinned full profile without installing a Python package. Keep partial
# downloads outside the SwiftPM resource directory until every file is verified.
python3 -I - <<'PYTHON' || exit 1
import hashlib
import json
import os
import shutil
from tempfile import TemporaryDirectory, mkdtemp
from pathlib import Path
import subprocess
from urllib.parse import quote

repo = "mattmireles/kokoro-coreml"
revision = "034f7741bf938fd6b4b9c75c22bc72cd795f908a"
package = Path("Packages/KoroKokoro")
dest = package / "Sources/KoroKokoro/Models/coreml"
paths = (package / "coreml-files.txt").read_text().splitlines()
stage = Path(".tmp/kokoro") / revision
curl = ["curl", "-fsSL", "--retry", "3", "--connect-timeout", "20"]


decoder = "coreml/kokoro_decoder_pre_multifunction.mlpackage"
separate = {name for name in paths if name.startswith("coreml/kokoro_decoder_pre_")}


def complete(root):
    stamp = root / "revision.txt"
    if not stamp.is_file() or stamp.read_text().strip() != revision:
        return False
    index = root / "sizes.json"
    if not index.is_file():
        return False
    sizes = json.loads(index.read_text())
    required = set(paths)
    if decoder + "/Manifest.json" in sizes:
        required = (required - separate) | {decoder}
        if any((root.parent / name).exists() for name in separate):
            return False
    for name, size in sizes.items():
        item = root.parent / name
        if not item.is_file() or item.stat().st_size != size:
            return False
    for name in required:
        item = root.parent / name
        if name.endswith(".mlpackage"):
            item = item / "Manifest.json"
        if not item.is_file() or not item.stat().st_size:
            return False
    return True


def valid(path, info):
    if not path.is_file() or path.stat().st_size != info["size"]:
        return False
    if info.get("lfs"):
        digest = hashlib.sha256()
        expected = info["lfs"]["sha256"]
    else:
        digest = hashlib.sha1(f"blob {info['size']}\0".encode())
        expected = info["blobId"]
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest() == expected


def compact():
    source = os.environ.get("KORO_DECODER_PRE")
    if not source:
        return
    source = Path(source).resolve()
    if (dest.parent / decoder).exists():
        return
    stage.mkdir(parents=True, exist_ok=True)
    work = Path(mkdtemp(dir=stage))
    merged = work / decoder
    shutil.copytree(source, merged)
    for file in ("Manifest.json", "Data/com.apple.CoreML/model.mlmodel",
                 "Data/com.apple.CoreML/weights/weight.bin"):
        if not (merged / file).is_file() or not (merged / file).stat().st_size:
            raise SystemExit(f"Incomplete multifunction package: {file}")
    with TemporaryDirectory(dir=work) as output:
        subprocess.run(["xcrun", "coremlcompiler", "compile", str(merged), output], check=True)
        metadata = Path(output) / merged.with_suffix(".mlmodelc").name / "metadata.json"
        functions = json.loads(metadata.read_text())[0]["functions"]
        expected = {Path(name).stem.replace("kokoro_decoder_pre_", "bucket_") for name in separate}
        if not expected.issubset({f["name"] for f in functions}):
            raise SystemExit("Decoder does not cover all Kokoro buckets")
    index = dest / "sizes.json"
    sizes = {k: v for k, v in json.loads(index.read_text()).items()
             if not any(k.startswith(name + "/") for name in separate)}
    sizes.update({str(p.relative_to(work)): p.stat().st_size
                  for p in merged.rglob("*") if p.is_file()})
    backup = work / "original"
    backup.mkdir()
    shutil.copy2(index, backup)
    merged.rename(dest.parent / decoder)
    try:
        for name in separate:
            (dest.parent / name).rename(backup / Path(name).name)
        index.write_text(json.dumps(sizes))
        if not complete(dest):
            raise SystemExit("Incomplete compact Kokoro profile")
    except BaseException:
        for old in backup.iterdir():
            old.replace(dest / old.name)
        (dest.parent / decoder).rename(merged)
        raise
    print(f"Installed multifunction decoder. Originals saved in {backup}")


def install():
    if complete(dest):
        print("Kokoro Core ML already installed.")
        return
    print("Downloading Kokoro Core ML models...", flush=True)
    url = f"https://huggingface.co/api/models/{repo}/revision/{revision}?blobs=true"
    files = json.loads(subprocess.check_output(curl + [url]))["siblings"]
    sizes = {}
    for name in paths:
        matches = [f for f in files if f["rfilename"] == name or f["rfilename"].startswith(name + "/")]
        if not matches:
            raise SystemExit(f"Missing resource in pinned Kokoro revision: {name}")
        for info in matches:
            key = info["rfilename"]
            if ".." in Path(key).parts:
                raise SystemExit(f"Invalid model path: {key}")
            sizes[key] = info["size"]
            target = stage / key
            if valid(target, info):
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            url = f"https://huggingface.co/{repo}/resolve/{revision}/{quote(key)}"
            subprocess.run(curl + [url, "-o", str(target)], check=True)
            if not valid(target, info):
                raise SystemExit(f"Checksum mismatch for {key}")
    ready = stage / "coreml"
    (ready / "sizes.json").write_text(json.dumps(sizes))
    (ready / "revision.txt").write_text(revision + "\n")
    if not complete(ready):
        raise SystemExit("Incomplete Kokoro Core ML profile")
    if dest.exists():
        backup = Path(mkdtemp(dir=stage)) / "previous"
        dest.rename(backup)
        print(f"Previous models preserved in {backup}")
    ready.rename(dest)
    print("Kokoro Core ML installed.")


try:
    install()
except subprocess.CalledProcessError:
    raise SystemExit("Kokoro download failed. Run bash setup_assets.sh again to retry.")

compact()
PYTHON

# Phonon: the app reads a Core ML bundle, which nobody publishes for this model with word
# timestamps and speaking rate. Export it here from the original sources: the gated
# gradium/phonon-40m-en checkpoint and the English voices of gradium/phonon-voices, with the
# export tool of the xn-ptts version Koro's Swift package pins. Needs Rust (rustup) and a
# Hugging Face token that has accepted the model's terms (HF_TOKEN or `hf auth login`).
# Optional: without it the app builds with Kokoro alone, from an empty bundle folder.
PHONON_DIR="PhononAssets/phonon-40m-en"
PHONON_TAG="v0.9.0-koro.1"                                 # = the ptts package version in Koro.xcodeproj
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
