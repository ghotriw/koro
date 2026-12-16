#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../../.."

# The pack sources live in ModelPacks/; carry over an installation from the old place.
OLD_COREML="Packages/KoroKokoro/Sources/KoroKokoro/Models/coreml"
if [ -d "$OLD_COREML" ] && [ ! -e ModelPacks/kokoro/coreml ]; then
    mkdir -p ModelPacks/kokoro && mv "$OLD_COREML" ModelPacks/kokoro/coreml || exit 1
    echo "Moved the Kokoro models to ModelPacks/kokoro/coreml."
fi

# Fetch the pinned full profile without installing a Python package. Keep partial
# downloads in the staging directory until every file is verified.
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
merged = {
    "coreml/kokoro_decoder_pre_multifunction.mlpackage":
        {n for n in paths if n.startswith("coreml/kokoro_decoder_pre_")},
    "coreml/kokoro_generator_fold_multifunction.mlpackage":
        {n for n in paths if n.startswith("coreml/kokoro_generator_fold_")
         and not n.startswith("coreml/kokoro_generator_fold_poly_")},
    "coreml/kokoro_generator_fold_poly_multifunction.mlpackage":
        {n for n in paths if n.startswith("coreml/kokoro_generator_fold_poly_")},
    "coreml/hybrid/hybrid_generator_multifunction.mlpackage":
        {n for n in paths if n.startswith("coreml/hybrid/hybrid_generator_r")},
}


def replaced(sizes):
    """Separate packages a merged package in `sizes` stands in for."""
    gone = set()
    for name, separate in merged.items():
        if name + "/Manifest.json" in sizes:
            gone |= separate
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
        print("No Python 3.10-3.12 with coremltools: keeping the separate Kokoro models.")
        return
    stage.mkdir(parents=True, exist_ok=True)
    work = Path(mkdtemp(dir=stage))
    out = work / "coreml"
    print("Merging the Kokoro models...", flush=True)
    result = subprocess.run([str(python), "-I", "Tools/ModelPublishing/Kokoro/merge_models.py",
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
            removed = merged[name]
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
        # The t256 pair comes from export_t256.sh, not from the download.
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
    raise SystemExit("Kokoro download failed. Run ./models.sh prepare kokoro again to retry.")

compact()
PYTHON

# Preserve a previously published pair. A new export can differ byte for byte.
for part in ane_front back; do
    package="ModelPacks/kokoro/coreml/kokoro_duration_${part}_t256.mlpackage"
    if [[ ! -s "$package/Manifest.json" || ! -s "$package/Data/com.apple.CoreML/model.mlmodel" || ! -s "$package/Data/com.apple.CoreML/weights/weight.bin" ]]; then
        bash Tools/ModelPublishing/Kokoro/export_t256.sh
        break
    fi
done
