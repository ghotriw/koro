"""Check that a Phonon bundle folder holds every file its bundle.json lists, by size and SHA-256.

Usage: python3 -I check_bundle.py <dir> [--exact]
--exact checks an assembled pack: it also needs the model card and the licenses, which an export does
not have, and fails on any other file the bundle does not list.
"""
import hashlib
import json
import sys
from pathlib import Path

DOCUMENTS = ("README.md", "LICENSE", "LICENSE-voices")

args = sys.argv[1:]
exact = "--exact" in args
args = [a for a in args if a != "--exact"]
if len(args) != 1:
    raise SystemExit(__doc__)
root = Path(args[0])
manifest = root / "bundle.json"
if not manifest.is_file():
    raise SystemExit(f"No bundle.json in {root}: run ./models.sh prepare phonon first.")
bundle = json.loads(manifest.read_text())

problems = []
for key in ("alignment", "duration_delta"):
    if not bundle.get(key):
        problems.append(f"bundle.json has no {key}: export with word timestamps and speaking rate")
listed = set()
for file in bundle["files"]:
    path = root / file["path"]
    listed.add(file["path"])
    if not path.is_file():
        problems.append(f"missing: {file['path']}")
        continue
    if path.stat().st_size != file["size"]:
        problems.append(f"wrong size: {file['path']}")
        continue
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            digest.update(block)
    if digest.hexdigest() != file["sha256"]:
        problems.append(f"wrong sha256: {file['path']}")
names = {Path(f["path"]).stem for f in bundle["files"] if f["path"].startswith("voices/")}
if not names or names != set(bundle.get("voices", [])):
    problems.append("the voices in bundle.json do not match its voice files")
if exact:
    problems += [f"missing: {name}" for name in DOCUMENTS if not (root / name).is_file()]
    extra = sorted(p.relative_to(root).as_posix() for p in root.rglob("*") if p.is_file())
    extra = [p for p in extra if p not in listed and p not in ("bundle.json", *DOCUMENTS)]
    problems += [f"not in bundle.json: {p}" for p in extra]

if problems:
    raise SystemExit(f"{root} is not a complete Phonon bundle:\n  " + "\n  ".join(problems))
total = sum(f["size"] for f in bundle["files"]) + manifest.stat().st_size
print(f"{root}: {len(bundle['files']) + 1} files, {total / 1048576:.0f} MiB, "
      f"{len(names)} voices, alignment {bundle['alignment']}.")
