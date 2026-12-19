"""Compare native Core Audio profiles on the inputs indexed by Bench.swift."""
import csv
import json
import os
from pathlib import Path
import re
import subprocess
import time

os.chdir(Path(__file__).resolve().parent)
out = Path("outputs")
names = json.loads((out / "inputs.js").read_text().split("=", 1)[1])
# Codec, sample rate in kHz (0 preserves input), kb/s, channels.
profiles = [
    ("aac", 0, 96, 2), ("aac", 0, 64, 1), ("aac", 32, 64, 1),
    ("aac", 24, 64, 1), ("aac", 24, 48, 1), ("aac", 16, 32, 1),
    ("opus", 48, 32, 1), ("opus", 48, 48, 1), ("opus", 48, 64, 1),
    ("opus", 48, 96, 2),
]


def info(path):
    report = subprocess.check_output(["afinfo", path], text=True)
    channels, rate, codec = re.search(r"Data format:\s+(\d+) ch,\s+(\d+) Hz, (\S+)", report).groups()
    duration = float(re.search(r"estimated duration: ([\d.]+)", report)[1])
    return int(channels), int(rate), codec, duration


def encode(index, src, profile, source):
    codec, khz, kbps, channels = profile
    rate = khz * 1000 or source[1]
    opus = codec == "opus"
    mode = f"{codec}-{khz}-{kbps}-{channels}"
    dest = out / f"{index}-{mode}.{'caf' if opus else 'm4a'}"
    dest.unlink(missing_ok=True)
    cmd = ["afconvert", "-f", "caff" if opus else "m4af", "-d", f"{codec}@{rate}",
           "-b", str(kbps * 1000), "-c", str(channels), src, dest]
    start = time.perf_counter()
    subprocess.run(cmd, check=True)
    elapsed = time.perf_counter() - start
    actual = info(dest)
    if actual[:3] != (channels, rate, codec) or abs(actual[3] - source[3]) > 0.1:
        raise ValueError((dest, source, actual))
    preview = dest
    remux = 0
    if opus:
        preview = dest.with_suffix(".ogg")
        start = time.perf_counter()
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", dest, "-c:a", "copy", preview], check=True)
        remux = time.perf_counter() - start
    label = f"{codec.upper()} · {khz or 'orig.'} kHz · {kbps} kbps · " + ("mono" if channels == 1 else "stereo")
    return dict(id=index, mode=mode, seconds=round(elapsed, 4), duration=actual[3],
                bytes=dest.stat().st_size, channels=channels, rate=rate, preview=preview.name,
                remux_seconds=round(remux, 4), preview_bytes=preview.stat().st_size, label=label)


rows = []
for index, name in enumerate(names):
    src = Path("../../.tmp/audio_tmp") / name
    source = info(src)
    for profile in profiles:
        row = encode(index, src, profile, source)
        rows.append(row)
        print(index, row["mode"], row["seconds"], row["bytes"], flush=True)
        with (out / "profiles.csv").open("w", newline="") as f:
            writer = csv.DictWriter(f, fieldnames=row.keys())
            writer.writeheader()
            writer.writerows(rows)
        (out / "profiles.js").write_text("window.profiles = " + json.dumps(rows, ensure_ascii=False))
