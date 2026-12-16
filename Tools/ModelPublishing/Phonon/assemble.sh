#!/bin/bash
# Collect exactly the files of the Phonon model pack into .tmp/packs/phonon, for publish_model.sh.
# Sources: ./models.sh prepare phonon.
set -euo pipefail
cd "$(dirname "$0")/../../.."

source=ModelPacks/phonon
out=.tmp/packs/phonon
check=Tools/ModelPublishing/Phonon/check_bundle.py

python3 -I "$check" "$source" >/dev/null
rm -rf "$out"
python3 -I - "$source" "$out" <<'PYTHON'
import json
import shutil
import sys
from pathlib import Path

source, out = map(Path, sys.argv[1:])
names = [f["path"] for f in json.loads((source / "bundle.json").read_text())["files"]] + ["bundle.json"]
for name in names:
    (out / name).parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source / name, out / name)
PYTHON
cp Tools/ModelPublishing/Phonon/model-card.md "$out/README.md"
python3 -I "$check" "$out" --exact
