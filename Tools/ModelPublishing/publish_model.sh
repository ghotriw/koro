#!/bin/bash
# Publish a model pack to Hugging Face and write the manifest the app downloads by.
# Usage: Tools/ModelPublishing/publish_model.sh <id> <dir> <hf-repo> [--verify-only <commit>]
# <dir> holds exactly the pack's files plus its documents: README.md (the model card), LICENSE and any
# LICENSE-<part>. Documents are uploaded, but the app does not download them: they are not compared and
# not in the manifest.
# --verify-only compares <dir> with an existing commit; nothing is uploaded or written.
# Needs the `hf` CLI, logged in with write access.
set -euo pipefail

usage="Usage: $0 <id> <dir> <hf-repo> [--verify-only <commit>]"
[ $# -eq 3 ] || { [ $# -eq 5 ] && [ "$4" = "--verify-only" ]; } || { echo "$usage"; exit 2; }
id=$1 repo=$3 commit=${5:-}
dir=$(cd "$2" && pwd)
cd "$(dirname "$0")/../.."

[[ $id =~ ^[a-z0-9][a-z0-9._-]*$ ]] || { echo "Bad model id: $id"; exit 2; }
if find "$dir" -name .DS_Store | grep -q .; then
    echo "Remove the .DS_Store files from $dir first."
    exit 1
fi

manifest=""
if [ "$#" -eq 5 ]; then
    [[ $commit =~ ^[0-9a-f]{40}$ ]] || { echo "Expected a full HF commit hash."; exit 2; }
else
    [ -s "$dir/README.md" ] && [ -s "$dir/LICENSE" ] || { echo "$dir needs a README.md and a LICENSE."; exit 1; }
    manifest="Koro/ModelManifests/$id.modelpack.json"
    output=$(hf upload "$repo" "$dir" . --repo-type model --exclude ".DS_Store" --delete "*" \
        --commit-message "Publish $id")
    echo "$output"
    # Pin the commit this upload made, not the branch, which may move meanwhile.
    commit=$(grep -oE '/commit/[0-9a-f]{40}' <<<"$output" | tail -1 | cut -d/ -f3 || true)
    [ -n "$commit" ] || { echo "No commit in the hf upload output."; exit 1; }
fi

python3 -I - "$id" "$dir" "$repo" "$commit" "$manifest" <<'PYTHON'
import hashlib
import json
import sys
import urllib.request
from pathlib import Path

pack_id, folder, repo, commit, manifest = sys.argv[1:]
root = Path(folder)
local = {p.relative_to(root).as_posix(): p for p in sorted(root.rglob("*")) if p.is_file()}


def is_document(name):
    return name in ("README.md", "LICENSE") or (name.startswith("LICENSE-") and "/" not in name)


local = {name: path for name, path in local.items() if not is_document(name)}


def digest(path, hasher):
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            hasher.update(block)
    return hasher.hexdigest()


url = f"https://huggingface.co/api/models/{repo}/revision/{commit}?blobs=true"
with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "publish_model"}), timeout=60) as reply:
    remote = {f["rfilename"]: f for f in json.load(reply)["siblings"]}
remote = {name: f for name, f in remote.items() if name != ".gitattributes" and not is_document(name)}

problems = [f"not published: {name}" for name in sorted(local.keys() - remote.keys())]
problems += [f"published but not in {root.name}: {name}" for name in sorted(remote.keys() - local.keys())]
files = []
for name, path in local.items():
    size = path.stat().st_size
    sha256 = digest(path, hashlib.sha256())
    files.append({"path": name, "size": size, "sha256": sha256})
    info = remote.get(name)
    if not info:
        continue
    if info.get("lfs"):
        same = info["lfs"]["sha256"] == sha256 and info["lfs"]["size"] == size
    else:
        same = info["blobId"] == digest(path, hashlib.sha1(f"blob {size}\0".encode()))
    if not same:
        problems.append(f"differs: {name}")

if problems:
    print(f"{repo}@{commit} does not match {folder}:", file=sys.stderr)
    print("\n".join("  " + p for p in problems), file=sys.stderr)
    sys.exit(1)
print(f"{repo}@{commit} matches {len(files)} files.")

if manifest:
    path = Path(manifest)
    path.parent.mkdir(parents=True, exist_ok=True)
    partial = path.with_suffix(".partial")
    partial.write_text(json.dumps(
        {"id": pack_id, "repository": repo, "revision": commit, "files": files}, indent=2) + "\n")
    partial.replace(path)
    print(f"Wrote {manifest}.")
PYTHON
