#!/bin/bash
# Collect exactly the files of the Kokoro model pack into .tmp/packs/kokoro, for publish_model.sh.
# Sources: ./models.sh prepare kokoro.
set -euo pipefail
cd "$(dirname "$0")/../../.."

python3 -I - <<'PYTHON'
import json
import shutil
from pathlib import Path

source = Path("ModelPacks/kokoro")
out = Path(".tmp/packs/kokoro")
extras = Path("Packages/KoroKokoro/pack-extra-files.txt").read_text().split()
voices = [name for name in extras if name.startswith("voices/")]

sizes = source / "coreml/sizes.json"
if not sizes.is_file():
    raise SystemExit("No Kokoro models: run ./models.sh prepare kokoro first.")
files = sorted(json.loads(sizes.read_text())) + ["coreml/revision.txt"]
for prefix in ("kokoro_generator_fold", "kokoro_generator_fold_poly"):
    if f"coreml/{prefix}_multifunction.mlpackage/Manifest.json" not in files:
        for seconds in (3, 7, 10, 15, 30):
            if f"coreml/{prefix}_{seconds}s.mlpackage/Manifest.json" not in files:
                raise SystemExit(f"Missing {prefix} bucket {seconds}s: run ./models.sh prepare kokoro first.")
for name in ("ane_front", "back"):
    package = source / f"coreml/kokoro_duration_{name}_t256.mlpackage"
    if not (package / "Manifest.json").is_file():
        raise SystemExit(f"Missing {package.name}: run ./models.sh prepare kokoro.")
    files += sorted(str(p.relative_to(source)) for p in package.rglob("*")
                    if p.is_file() and p.name != ".DS_Store")
files += voices + [Path(name).name for name in extras if name.startswith("runtime/")]

missing = [name for name in files if not (source / name).is_file()]
if missing:
    raise SystemExit("Missing from the pack sources:\n  " + "\n  ".join(missing))
short = [name for name in voices if (source / name).stat().st_size != 510 * 256 * 4]
if short:
    raise SystemExit("Voices of the wrong size: " + ", ".join(short))

shutil.rmtree(out, ignore_errors=True)
for name in files:
    (out / name).parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source / name, out / name)
shutil.copyfile("Tools/ModelPublishing/Kokoro/model-card.md", out / "README.md")
shutil.copyfile("LICENSES/Apache-2.0.txt", out / "LICENSE")
if any(out.rglob(".DS_Store")):
    raise SystemExit("The assembled pack contains .DS_Store")
total = sum((out / name).stat().st_size for name in files)
print(f"Assembled {len(files)} files, {total / 1048576:.0f} MiB, in {out}.")
PYTHON
