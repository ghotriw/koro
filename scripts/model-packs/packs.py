import hashlib
import json
import re
import shutil
import subprocess
import sys
import urllib.parse
import urllib.request
from pathlib import Path

PHONON = ("gradium/phonon-40m-en", "7f272ab628805f627d4551034d9b7be3555723e9")
VOICES = ("gradium/phonon-voices", "a0637bef1714e5a42545a52932fedd71ed9ed522")
# Narrators. The "characters" of the catalog are roles.
LOCALES = ("en-us", "en-gb")
# The head and the shift that ptts has for this checkpoint.
ALIGNMENT = {"layer": 6, "head": 0, "shift_s": 0.225}
EXPORTER = ("https://github.com/ghotriw/xn-ptts.git", "v0.9.0-koro.2")
ALIGNER = "https://github.com/ghotriw/speech-align/releases/download/models-1/"
# What the sources have to be, by SHA-256.
SUMS = {
    "model.q8.gguf": "f6acc8f43cb296be31341b4428a6f01b6402659cd0039b624c4aea224936cf95",
    "tokenizer.json": "691a00068fa7b989f2f3e5ae5daa2d1a5bb319f2d5360deafcfb19a8bb6e7936",
    "config.json": "da7e696845336a8a3ccc31402f18b3df30876cb563860c8b2cf3a90fa2af09cb",
    "conformer-ctc-small-en-int8.onnx": "66cfde4ce0b6da9e1a4352e58f0c968f87da23070cf229c81ae0d520cddad2a2",
    "conformer-ctc-small-en.mlpackage.zip": "ddb824c86611dfccf2bd079d14ed64da3c275c7d96db770277b78ab6f3bfba9d",
}
REPOSITORIES = {
    "phonon-apple": "ghotriw/koro-phonon-40m-en-coreml",
    "phonon-cpu": "ghotriw/koro-phonon-40m-en-cpu",
    "aligner": "ghotriw/koro-aligner-en",
}
# Named in the audio they make, on every system the same.
VERSIONS = {"phonon": "phonon-40m-en", "aligner": "conformer-ctc-small-en"}
LICENSES = {
    "phonon-apple": {"LICENSE": "CC-BY-NC-4.0", "LICENSE-voices": "Apache-2.0"},
    "phonon-cpu": {"LICENSE": "CC-BY-NC-4.0", "LICENSE-voices": "Apache-2.0"},
    "aligner": {"LICENSE": "CC-BY-4.0"},
}
COMPILED = ("model.mil", "metadata.json", "coremldata.bin", "analytics/coremldata.bin", "weights/weight.bin")

HERE = Path("scripts/model-packs")
SOURCES = Path(".tmp/model-sources")
PACKS = Path(".tmp/packs")
MANIFESTS = Path("crates/koro-work/manifests")


def digest(path, hasher=None):
    hasher = hasher or hashlib.sha256()
    with path.open("rb") as stream:
        while block := stream.read(1 << 20):
            hasher.update(block)
    return hasher.hexdigest()


def is_right(path, sha256):
    return path.is_file() and digest(path) == sha256


def copy(source, target):
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source, target)


def files(folder):
    """Those of the model, without the card and the licenses."""
    found = {path.relative_to(folder).as_posix(): path for path in sorted(folder.rglob("*")) if path.is_file()}
    return {name: path for name, path in found.items() if name != "README.md" and not name.startswith("LICENSE")}


# --- prepare


def fetch(url, target):
    """Into place only when it is whole."""
    target.parent.mkdir(parents=True, exist_ok=True)
    part = target.with_name(target.name + ".part")
    with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "model-packs"}), timeout=60) as reply:
        with part.open("wb") as stream:
            shutil.copyfileobj(reply, stream, 1 << 20)
    part.replace(target)


def hub(source, name):
    repository, revision = source
    return f"https://huggingface.co/{repository}/resolve/{revision}/{urllib.parse.quote(name)}"


def gated(name, folder):
    """With the login of the hf tool."""
    repository, revision = PHONON
    subprocess.run(["hf", "download", repository, name, "--revision", revision, "--local-dir", str(folder)], check=True)


def prepare_catalog():
    """The narrators as Gradium publishes them, each under its name, which is what the engine calls it. Gives the names."""
    folder = SOURCES / "catalog"
    catalog = folder / "voices.jsonl"
    if not catalog.is_file():
        fetch(hub(VOICES, "voices.jsonl"), catalog)
    names = []
    for line in catalog.read_text().splitlines():
        voice = json.loads(line)
        if voice.get("language") == "en" and voice.get("locale") in LOCALES:
            names.append(voice["name"])
            file = folder / f"{voice['name']}.safetensors"
            if not file.is_file():
                fetch(hub(VOICES, voice["filename"]), file)
    return names


def prepare_phonon_cpu():
    folder = SOURCES / "phonon"
    for name in ("model.q8.gguf", "tokenizer.json"):
        if not is_right(folder / name, SUMS[name]):
            gated(name, folder)
    if not is_right(folder / "config.json", SUMS["config.json"]):
        gated("config.json", folder)
        config = json.loads((folder / "config.json").read_text())
        config["alignment"] = ALIGNMENT
        (folder / "config.json").write_text(json.dumps(config, indent=2, ensure_ascii=False))
    # Not those of the catalog: the export to Core ML brings them into the form this model listens to, and they are tried on a phone.
    for file in narrators():
        if not is_right(SOURCES / file["path"], file["sha256"]):
            pack = published_for_apple()
            fetch(hub((pack["repository"], pack["revision"]), file["path"]), SOURCES / file["path"])


def published_for_apple():
    return json.loads((MANIFESTS / "phonon-apple.json").read_text())


def offered():
    """The names of the voices that the apps offer."""
    table = Path("crates/koro-work/src/voices.rs").read_text()
    names = {name for names in re.findall(r"&\[([^\]&]+)\]", table) for name in re.findall(r'"([^"]+)"', names)}
    return names if len(names) > 10 else sys.exit("the voices of koro-work cannot be read")


def narrators():
    names = offered()
    return [file for file in published_for_apple()["files"] if file["path"].startswith("voices/") and Path(file["path"]).stem in names]


def prepare_phonon_apple():
    out = SOURCES / "phonon-apple"
    stamp = SOURCES / "phonon-apple.export"
    made_of = json.dumps([PHONON, VOICES, LOCALES, EXPORTER])
    if stamp.is_file() and stamp.read_text() == made_of and (out / "bundle.json").is_file():
        return
    names = prepare_catalog()
    voices = SOURCES / "narrators"
    shutil.rmtree(voices, ignore_errors=True)
    for name in names:
        copy(SOURCES / "catalog" / f"{name}.safetensors", voices / f"{name}.safetensors")
    address, tag = EXPORTER
    source = SOURCES / f"xn-ptts-{tag}"
    if not source.is_dir():
        subprocess.run(["git", "clone", "--quiet", "--depth", "1", "--branch", tag, address, str(source)], check=True)
    shutil.rmtree(out, ignore_errors=True)
    export = ["cargo", "run", "--quiet", "--release", "-p", "ptts", "--example", "export_coreml", "--features", "hub", "--"]
    options = [str(out.absolute()), "--model", "hf://" + "@".join(PHONON), "--voices", str(voices.absolute()), "--alignment"]
    subprocess.run(export + options, cwd=source, check=True)
    stamp.write_text(made_of)


def prepare_aligner():
    folder = SOURCES / "aligner"
    onnx, package = "conformer-ctc-small-en-int8.onnx", "conformer-ctc-small-en.mlpackage.zip"
    for name in (onnx, package):
        if not is_right(folder / name, SUMS[name]):
            fetch(ALIGNER + name, folder / name)
            pinned(name, folder / name)
    unpacked = folder / "unpacked"
    shutil.rmtree(unpacked, ignore_errors=True)
    subprocess.run(["ditto", "-x", "-k", str(folder / package), str(unpacked)], check=True)
    [model] = unpacked.rglob("*.mlpackage")
    shutil.rmtree(folder / "compiled", ignore_errors=True)
    (folder / "compiled").mkdir()
    subprocess.run(["xcrun", "coremlcompiler", "compile", str(model), str(folder / "compiled")], check=True, stdout=subprocess.DEVNULL)


# --- build


def pinned(name, path):
    """Nothing else is ever published under these names."""
    if not is_right(path, SUMS[name]):
        sys.exit(f"{path} is missing or another file than expected. Run packs.sh prepare first.")
    return path


def build(pack):
    out = PACKS / pack
    shutil.rmtree(out, ignore_errors=True)
    if pack == "aligner":
        folder = SOURCES / "aligner"
        copy(pinned("conformer-ctc-small-en-int8.onnx", folder / "conformer-ctc-small-en-int8.onnx"), out / "conformer.onnx")
        for name in COMPILED:
            compiled = folder / "compiled/conformer-ctc-small-en.mlmodelc" / name
            if not compiled.is_file():
                sys.exit(f"{compiled} is missing. Run packs.sh prepare first.")
            copy(compiled, out / "conformer.mlmodelc" / name)
    elif pack == "phonon-cpu":
        for name in ("model.q8.gguf", "tokenizer.json", "config.json"):
            copy(pinned(name, SOURCES / "phonon" / name), out / name)
        for file in narrators():
            if not is_right(SOURCES / file["path"], file["sha256"]):
                sys.exit(f"{SOURCES / file['path']} is missing or another file than expected. Run packs.sh prepare first.")
            copy(SOURCES / file["path"], out / file["path"])
    else:
        for name in bundled(SOURCES / "phonon-apple"):
            copy(SOURCES / "phonon-apple" / name, out / name)
    copy(HERE / f"{pack}.md", out / "README.md")
    for name, license in LICENSES[pack].items():
        copy(HERE / f"licenses/{license}.txt", out / name)
    check(pack)
    size = sum(path.stat().st_size for path in files(out).values())
    print(f"{out}: {len(files(out))} files, {size / 1e6:.1f} MB")


def bundled(folder):
    """The files of an export to Core ML, each compared with what the export says of it."""
    if not (folder / "bundle.json").is_file():
        sys.exit(f"No export in {folder}. Run packs.sh prepare first.")
    bundle = json.loads((folder / "bundle.json").read_text())
    if not bundle.get("alignment") or not bundle.get("duration_delta"):
        sys.exit("the export has no word timestamps or no speaking rate")
    for file in bundle["files"]:
        if not is_right(folder / file["path"], file["sha256"]):
            sys.exit(f"{file['path']} is not what the export wrote")
    return ["bundle.json"] + [file["path"] for file in bundle["files"]]


def check(pack):
    """That it is whole."""
    names = set(files(PACKS / pack))
    if pack == "aligner":
        expected = {"conformer.onnx", *(f"conformer.mlmodelc/{name}" for name in COMPILED)}
    else:
        apple = {"bundle.json", "host.safetensors", "tokenizer.json"}
        expected = apple if pack == "phonon-apple" else {"model.q8.gguf", "config.json", "tokenizer.json"}
        expected |= {f"voices/{name}.safetensors" for name in offered()}
    if missing := expected - names:
        sys.exit(f"{PACKS / pack} is not whole: {', '.join(sorted(missing))}. Run packs.sh build first.")


# --- publish


def pin(pack, commit):
    """Compares the build with what is published, file by file, and writes the manifests."""
    check(pack)
    repository = REPOSITORIES[pack]
    url = f"https://huggingface.co/api/models/{repository}/revision/{commit}?blobs=true"
    with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "model-packs"}), timeout=60) as reply:
        remote = {file["rfilename"]: file for file in json.load(reply)["siblings"]}
    found = []
    for name, path in files(PACKS / pack).items():
        size, sha256 = path.stat().st_size, digest(path)
        there = remote.get(name) or sys.exit(f"{repository} has no {name}")
        if there.get("lfs"):
            same = there["lfs"]["sha256"] == sha256
        else:
            same = there["blobId"] == digest(path, hashlib.sha1(f"blob {size}\0".encode()))
        if not same:
            sys.exit(f"{repository} has another {name}")
        found.append({"path": name, "size": size, "sha256": sha256})
    if pack == "aligner":
        write("aligner-apple", pack, commit, [file for file in found if file["path"].startswith("conformer.mlmodelc/")])
        write("aligner-cpu", pack, commit, [file for file in found if file["path"] == "conformer.onnx"])
    else:
        write(pack, pack, commit, found)


def write(name, pack, commit, files):
    id = name.split("-")[0]
    # Core ML compiles the packages beside them.
    unpacked = sum(file["size"] for file in files if ".mlpackage/" in file["path"])
    manifest = {"id": id, "version": VERSIONS[id], "repository": REPOSITORIES[pack], "revision": commit}
    manifest |= {"unpacked": unpacked, "files": files}
    path = MANIFESTS / f"{name}.json"
    path.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n")
    print(f"wrote {path}")


def publish(pack):
    build(pack)
    upload = ["hf", "upload", REPOSITORIES[pack], str(PACKS / pack), ".", "--repo-type", "model"]
    upload += ["--exclude", ".DS_Store", "--delete", "*", "--commit-message", f"Publish {pack}"]
    told = subprocess.run(upload, check=True, capture_output=True, text=True).stdout
    print(told)
    # The commit of this upload, and not the branch, which can move meanwhile.
    commit = re.findall(r"/commit/([0-9a-f]{40})", told)
    pin(pack, commit[-1] if commit else sys.exit("the upload did not tell its commit; use packs.sh pin"))


prepare = {"phonon-apple": prepare_phonon_apple, "phonon-cpu": prepare_phonon_cpu, "aligner": prepare_aligner}
match sys.argv[1:]:
    case ["prepare", pack] if pack in REPOSITORIES:
        prepare[pack]()
    case ["build", pack] if pack in REPOSITORIES:
        build(pack)
    case ["publish", pack] if pack in REPOSITORIES:
        publish(pack)
    case ["pin", pack, commit] if pack in REPOSITORIES and re.fullmatch("[0-9a-f]{40}", commit):
        pin(pack, commit)
    case _:
        sys.exit(f"Usage: packs.sh prepare|build|publish PACK, or pin PACK COMMIT. A PACK is one of {', '.join(REPOSITORIES)}")
