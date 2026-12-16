"""Install the optional full Kokoro model set before building the app."""
from pathlib import Path
from tempfile import TemporaryDirectory
from shutil import copytree
from huggingface_hub import snapshot_download

REVISION = "034f7741bf938fd6b4b9c75c22bc72cd795f908a"
PACKAGE = Path(__file__).resolve().parent / "Packages/KoroKokoro"
DEST = PACKAGE / "Sources/KoroKokoro/Models/coreml"


def main():
    paths = (PACKAGE / "coreml-files.txt").read_text().splitlines()
    if DEST.exists():
        if (DEST / "revision.txt").read_text().strip() == REVISION:
            print("Kokoro Core ML already installed.")
            return
        raise SystemExit(f"Move the previous model set out of {DEST} first.")
    patterns = [p + "/**" if p.endswith(".mlpackage") else p for p in paths]
    snapshot = Path(snapshot_download("mattmireles/kokoro-coreml", revision=REVISION,
                                      allow_patterns=patterns, max_workers=3))
    with TemporaryDirectory(dir=PACKAGE) as temp:
        root = Path(temp)
        for name in paths:
            src = snapshot / name
            dst = root / name
            dst.parent.mkdir(parents=True, exist_ok=True)
            if name.endswith(".mlpackage"):
                if not (src / "Manifest.json").is_file():
                    raise SystemExit(f"Missing package at {src}")
                copytree(src, dst)
            else:
                dst.write_bytes(src.read_bytes())
        (root / "coreml/revision.txt").write_text(REVISION + "\n")
        (root / "coreml").rename(DEST)
    print(f"Installed {len(paths)} Core ML resources.")


if __name__ == "__main__":
    main()
