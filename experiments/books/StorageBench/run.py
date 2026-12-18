#!/usr/bin/env python3 -I
"""Runs the StorageBench scenarios 5 times per variant and prints medians as Markdown.

    ./run.py /abs/path/book1.epub /abs/path/book2.epub

Each run is a separate process of the release binary. The store lives in a fresh temporary folder that is removed at
the end. The OS file cache is warm (purging it needs root); the first run of a scenario is included in the median.
"""
import os
import re
import shutil
import statistics
import subprocess
import sys
import tempfile

RUNS = 5
HERE = os.path.dirname(os.path.abspath(__file__))
BIN = os.path.join(HERE, ".build", "release", "StorageBench")
VARIANTS = ["A", "B", "C", "D"]


def run(args, env):
    out = subprocess.run([BIN] + args, env=env, capture_output=True, text=True, check=True).stdout
    return out


def fields(line):
    return dict(part.split("=", 1) for part in line.split()[1:])


def result(out):
    line = next(l for l in out.splitlines() if l.startswith("RESULT"))
    return {k: (float(v) if re.fullmatch(r"-?[\d.]+", v) else v) for k, v in fields(line).items()}


def med(values):
    return statistics.median(values)


def scenario(args, env):
    runs = [result(run(args, env)) for _ in range(RUNS)]
    keys = [k for k in runs[0] if k.endswith("Ms") or k in ("ms", "footprintMB", "peakMB")]
    return {k: med([r[k] for r in runs]) for k in keys}


def row(name, r):
    return f"| {name} | {r['ms']:.1f} | {r['footprintMB']:.1f} | {r['peakMB']:.1f} |"


def header():
    return "| Scenario | Time, ms | Footprint growth, MB | Peak growth, MB |\n|---|---:|---:|---:|"


def main():
    books = sys.argv[1:]
    if not books or not all(os.path.isabs(b) for b in books):
        sys.exit("pass absolute EPUB paths")
    work = tempfile.mkdtemp(prefix="storagebench.")
    env = dict(os.environ, STORAGE_BENCH_DIR=work)
    try:
        for book in books:
            print(f"\n### {os.path.basename(book)}\n")
            sizes = run(["sizes", book], env)
            print("```\n" + sizes.strip() + "\n```\n")
            for variant in VARIANTS:
                info = None
                writes = []
                for _ in range(RUNS):
                    out = run(["write", variant, book], env)
                    writes.append(result(out))
                    info = fields(next(l for l in out.splitlines() if l.startswith("INFO")))
                disk = fields(run(["disk", variant], env).strip())
                print(f"**Variant {variant}**: {info['chapters']} chapters; at rest {int(disk['totalBytes'])/1e6:.1f} MB "
                      f"(sqlite {int(disk['sqliteBytes'])/1e6:.1f} MB, {disk['externalFiles']} external files, "
                      f"{disk['documentFiles']} document files)\n")
                print(header())
                print(row("write (open store, insert, save)", {k: med([w[k] for w in writes]) for k in ("ms", "footprintMB", "peakMB")}))
                print(row("list", scenario(["list", variant], env)))
                if variant != "C":
                    print(row("list, propertiesToFetch", scenario(["list", variant, "--partial"], env)))
                print(row("hashes", scenario(["hashes", variant], env)))
                for label, key in (("median", "median"), ("largest", "largest")):
                    index = info[key]
                    r = scenario(["open", variant, index], env)
                    # The marks are cumulative times from the start; print the steps.
                    steps = f"open store {r['openMs']:.1f}, load {r['loadMs']-r['openMs']:.1f}, verify {r['verifyMs']-r['loadMs']:.1f}, decode {r['decodeMs']-r['verifyMs']:.1f}, project {r['projectMs']-r['decodeMs']:.1f}"
                    print(row(f"open {label} chapter ({steps})", r))
                print()
        print("\n### Large documents (synthetic: 300 documents of 256 KiB, random bytes)\n")
        for variant in VARIANTS:
            run(["write-synthetic", variant, "300", str(256 * 1024)], env)
            disk = fields(run(["disk", variant], env).strip())
            print(f"**Variant {variant}**: at rest {int(disk['totalBytes'])/1e6:.1f} MB "
                  f"(sqlite {int(disk['sqliteBytes'])/1e6:.1f} MB, {disk['externalFiles']} external files, "
                  f"{disk['documentFiles']} document files)\n")
            print(header())
            print(row("list", scenario(["list", variant], env)))
            if variant != "C":
                print(row("list, propertiesToFetch", scenario(["list", variant, "--partial"], env)))
            print(row("hashes", scenario(["hashes", variant], env)))
            print()
    finally:
        shutil.rmtree(work, ignore_errors=True)


main()
