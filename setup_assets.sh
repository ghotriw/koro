#!/bin/bash

cd "$(dirname "$0")" || exit 1

# The pack sources live in ModelPacks/; carry over an installation from the old place.
OLD_COREML="Packages/KoroKokoro/Sources/KoroKokoro/Models/coreml"
if [ -d "$OLD_COREML" ] && [ ! -e ModelPacks/kokoro/coreml ]; then
    mkdir -p ModelPacks/kokoro && mv "$OLD_COREML" ModelPacks/kokoro/coreml || exit 1
    echo "Moved the Kokoro models to ModelPacks/kokoro/coreml."
fi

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
pack = Path("ModelPacks/kokoro")
dest = pack / "coreml"
paths = (package / "coreml-files.txt").read_text().splitlines()
stage = Path(".tmp/kokoro") / revision
curl = ["curl", "-fsSL", "--retry", "3", "--connect-timeout", "20"]


# Bucketed stages merged into one multifunction package each (weights stored once).
# The native-sin folded generators go too: only A17 Pro and newer prefer them,
# and those fall back to the polynomial ones.
merged = {
    "coreml/kokoro_decoder_pre_multifunction.mlpackage":
        {n for n in paths if n.startswith("coreml/kokoro_decoder_pre_")},
    "coreml/kokoro_generator_fold_poly_multifunction.mlpackage":
        {n for n in paths if n.startswith("coreml/kokoro_generator_fold_poly_")},
    "coreml/hybrid/hybrid_generator_multifunction.mlpackage":
        {n for n in paths if n.startswith("coreml/hybrid/hybrid_generator_r")},
}
native_fold = {n for n in paths if n.startswith("coreml/kokoro_generator_fold_")
               and not n.startswith("coreml/kokoro_generator_fold_poly_")}
fold_poly = "coreml/kokoro_generator_fold_poly_multifunction.mlpackage"


def replaced(sizes):
    """Separate packages a merged package in `sizes` stands in for."""
    gone = set()
    for name, separate in merged.items():
        if name + "/Manifest.json" in sizes:
            gone |= separate
            if name == fold_poly:
                gone |= native_fold
    return gone


def complete(root):
    stamp = root / "revision.txt"
    if not stamp.is_file() or stamp.read_text().strip() != revision:
        return False
    index = root / "sizes.json"
    if not index.is_file():
        return False
    sizes = json.loads(index.read_text())
    gone = replaced(sizes)
    if any((root.parent / name).exists() for name in gone):
        return False
    required = (set(paths) - gone) | {p for p in merged if p + "/Manifest.json" in sizes}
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


def merge_python():
    """A Python with coremltools 8 and its native modules, or None."""
    venv = Path(".tmp/coremltools")
    python = venv / "bin/python"
    if not python.is_file():
        base = next((shutil.which(v) for v in ("python3.12", "python3.11", "python3.10") if shutil.which(v)), None)
        if not base:
            return None
        print("Creating .tmp/coremltools for merging the Kokoro models...", flush=True)
        subprocess.run([base, "-m", "venv", str(venv)], check=True)
        subprocess.run([str(python), "-m", "pip", "install", "-q", "coremltools==8.3.0"], check=True)
    check = "import coremltools; from coremltools import libmilstoragepython, libcoremlpython"
    if subprocess.run([str(python), "-I", "-c", check], capture_output=True).returncode:
        return None
    return python


def compiled_functions(package, work):
    with TemporaryDirectory(dir=work) as output:
        subprocess.run(["xcrun", "coremlcompiler", "compile", str(package), output],
                       check=True, stdout=subprocess.DEVNULL)
        metadata = Path(output) / package.with_suffix(".mlmodelc").name / "metadata.json"
        return {f["name"] for f in json.loads(metadata.read_text())[0]["functions"]}


def compact():
    """Replace the separate bucketed packages with merged ones (KORO_KOKORO_MERGE=0 skips)."""
    if os.environ.get("KORO_KOKORO_MERGE") == "0":
        return
    index = dest / "sizes.json"
    sizes = json.loads(index.read_text())
    todo = [p for p in merged if p + "/Manifest.json" not in sizes]
    if not todo:
        return
    python = merge_python()
    if not python:
        print("No Python 3.10-3.12 with coremltools: keeping the separate Kokoro models (884 MiB).")
        return
    stage.mkdir(parents=True, exist_ok=True)
    work = Path(mkdtemp(dir=stage))
    out = work / "coreml"
    print("Merging the Kokoro models...", flush=True)
    result = subprocess.run([str(python), "-I", "scripts/merge_kokoro_models.py",
                             "--models-dir", str(dest), "--out", str(out)], capture_output=True, text=True)
    if result.returncode:
        print(result.stderr[-2000:])
        raise SystemExit("Merging the Kokoro models failed; the separate models are untouched.")
    plan = json.loads((dest / "hybrid/plan.json").read_text())
    for name in todo:
        built = work / name
        separate = merged[name]
        if name.endswith("hybrid_generator_multifunction.mlpackage"):
            expected = {f"r{Path(n).stem.removeprefix('hybrid_generator_r')}_{f}"
                        for n in separate for f in plan["functions"]}
        else:
            expected = {"bucket_" + Path(n).stem.rsplit("_", 1)[1] for n in separate}
        if not built.is_dir() or not expected <= compiled_functions(built, work):
            raise SystemExit(f"Merged {Path(name).name} does not cover every bucket")
    backup = work / "original"
    backup.mkdir()
    shutil.copy2(index, backup)
    moved = []
    try:
        for name in todo:
            removed = merged[name] | (native_fold if name == fold_poly else set())
            for old in sorted(removed):
                if (dest.parent / old).exists():
                    target = backup / old
                    target.parent.mkdir(parents=True, exist_ok=True)
                    (dest.parent / old).rename(target)
                    moved.append((target, dest.parent / old))
            (work / name).rename(dest.parent / name)
            moved.append((dest.parent / name, work / name))
            sizes = {k: v for k, v in sizes.items() if not any(k.startswith(n + "/") for n in removed)}
            sizes.update({str(p.relative_to(dest.parent)): p.stat().st_size
                          for p in (dest.parent / name).rglob("*") if p.is_file()})
        index.write_text(json.dumps(sizes))
        if not complete(dest):
            raise SystemExit("Incomplete merged Kokoro profile")
    except BaseException:
        for now, restore in reversed(moved):
            now.rename(restore)
        shutil.copy2(backup / "sizes.json", index)
        raise
    print(f"Merged the Kokoro models. Originals saved in {backup}")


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
    previous = None
    if dest.exists():
        previous = Path(mkdtemp(dir=stage)) / "previous"
        dest.rename(previous)
        print(f"Previous models preserved in {previous}")
    dest.parent.mkdir(parents=True, exist_ok=True)
    ready.rename(dest)
    if previous:
        # The t256 pair comes from scripts/export_kokoro_t256.sh, not from the download.
        for pair in previous.glob("*_t256.mlpackage"):
            pair.rename(dest / pair.name)
    print("Kokoro Core ML installed.")


def install_extras():
    """Voices and runtime files the app downloads with the models, from the same revision."""
    extras = (package / "pack-extra-files.txt").read_text().split()
    targets = {name: pack / (name if name.startswith("voices/") else Path(name).name) for name in extras}
    stamp = pack / "extras.json"
    if stamp.is_file():
        done = json.loads(stamp.read_text())
        if done["revision"] == revision and done["sizes"].keys() == targets.keys() and all(
                targets[n].is_file() and targets[n].stat().st_size == size for n, size in done["sizes"].items()):
            return
    print("Downloading the Kokoro voices and runtime files...", flush=True)
    url = f"https://huggingface.co/api/models/{repo}/revision/{revision}?blobs=true"
    files = {f["rfilename"]: f for f in json.loads(subprocess.check_output(curl + [url]))["siblings"]}
    for name, target in targets.items():
        info = files.get(name)
        if not info:
            raise SystemExit(f"Missing resource in pinned Kokoro revision: {name}")
        if valid(target, info):
            continue
        partial = stage / name
        partial.parent.mkdir(parents=True, exist_ok=True)
        url = f"https://huggingface.co/{repo}/resolve/{revision}/{quote(name)}"
        subprocess.run(curl + [url, "-o", str(partial)], check=True)
        if not valid(partial, info):
            raise SystemExit(f"Checksum mismatch for {name}")
        target.parent.mkdir(parents=True, exist_ok=True)
        partial.rename(target)
    stamp.write_text(json.dumps({"revision": revision, "sizes": {n: files[n]["size"] for n in targets}}))


try:
    install()
    install_extras()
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
