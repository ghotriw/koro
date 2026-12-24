#!/usr/bin/env python3 -I
"""Runs the LongBookBench scenarios 5 times each and prints medians as Markdown.

    swift build -c release -Xswiftc -enable-testing        (in this folder)
    ./run.py /abs/path/book.epub

Every run is a separate process of the release binary on a library in a fresh temporary folder, removed at the end.
The OS file cache is warm (purging it needs root). The first run of each scenario is included in the median.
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
BIN = os.path.join(HERE, ".build", "release", "LongBookBench")


def run(args, env, extra_args=()):
    proc = subprocess.run([BIN] + list(args) + list(extra_args), env=env, capture_output=True, text=True)
    if proc.returncode != 0:
        sys.exit(f"{args} failed: {proc.stderr[-2000:]}")
    return proc.stderr


def result(stderr):
    line = next(l for l in stderr.splitlines() if l.startswith("RESULT"))
    out = {}
    for part in line.split()[1:]:
        key, value = part.split("=", 1)
        out[key] = float(value) if re.fullmatch(r"-?[\d.]+", value) else value
    return out


def scenario(args, env):
    runs = [result(run(args, env)) for _ in range(RUNS)]
    numeric = [k for k, v in runs[0].items() if isinstance(v, float)]
    med = {k: statistics.median(r[k] for r in runs) for k in numeric}
    med.update({k: v for k, v in runs[0].items() if not isinstance(v, float)})
    med["_min"] = min(r["ms"] for r in runs)
    med["_max"] = max(r["ms"] for r in runs)
    return med


def steps(r):
    return ", ".join(f"{k[:-2]} {v:.1f}" for k, v in r.items() if k.endswith("Ms") and k != "ms")


def main():
    if len(sys.argv) != 2 or not os.path.isabs(sys.argv[1]):
        sys.exit("pass the absolute path of an EPUB")
    book = sys.argv[1]
    work = tempfile.mkdtemp(prefix="longbook.")
    env = dict(os.environ, LONGBOOK_BENCH_DIR=work)
    try:
        imports = [result(run(["import", book], env)) for _ in range(RUNS)]
        imp = {k: statistics.median(r[k] for r in imports) for k, v in imports[0].items() if isinstance(v, float)}
        print(f"### Import ({int(imports[0]['chapters'])} chapters)\n")
        print(f"time {imp['ms']:.0f} ms (min {min(r['ms'] for r in imports):.0f}, max {max(r['ms'] for r in imports):.0f}); "
              f"footprint growth {imp['footprintMB']:.1f} MB, peak growth {imp['peakMB']:.1f} MB")
        print("phases (start of each, ms from the start of the import): "
              + ", ".join(f"{k[3:]} {imp[k]:.0f}" for k in sorted(imp, key=lambda k: imp[k]) if k.startswith("at_")))
        print(f"steps: {steps(imp)}\n")
        sys.stdout.write(subprocess.run([BIN, "prepare"], env=env, capture_output=True, text=True).stdout)
        print()
        print("| Scenario | ms (median) | min–max | footprint MB | peak MB | steps, ms |\n|---|---:|---:|---:|---:|---|")
        cases = [
            ("library: folder list", ["library"]),
            ("book screen, one body evaluation", ["book"]),
            ("chapter, median, no timings", ["chapter", "plain", "median"]),
            ("chapter, median, with timings", ["chapter", "timed", "median"]),
            ("chapter, longest, no timings", ["chapter", "plain", "largest"]),
            ("chapter, longest, with timings", ["chapter", "timed", "largest"]),
            ("reader body: key of the book", ["readerkey"]),
            ("book text, whole book", ["booktext"]),
            ("sync, no changes", ["manifest"]),
            ("hash incoming files", ["hashes"]),
        ]
        details = []
        for name, args in cases:
            r = scenario(args, env)
            if args == ["book"]:
                # What one evaluation of the screen's body does; the sort and key steps are diagnostics.
                body = sum(r[k + "Ms"] for k in ("fetchFolder", "entries", "sortChapters", "idDictionary", "decodeContents", "contentsTree", "flatten", "rowLookups", "progress", "resume"))
                r["bodyEvaluationMs"] = body
                print(f"\n(book screen: one body evaluation without the diagnostic steps = {body:.0f} ms)\n")
            print(f"| {name} | {r['ms']:.1f} | {r['_min']:.1f}–{r['_max']:.1f} | {r['footprintMB']:.1f} | {r['peakMB']:.1f} | {steps(r)} |")
            details.append((name, {k: v for k, v in r.items() if not k.endswith("Ms") and not k.startswith("_") and k not in ("ms", "footprintMB", "peakMB")}))
        print()
        for name, d in details:
            print(f"- {name}: " + ", ".join(f"{k}={v:g}" if isinstance(v, float) else f"{k}={v}" for k, v in d.items()))
        # Is a BookManifest loaded by the library's folder list?
        for args, label in ((["library"], "library"), (["book"], "book screen")):
            log = run(args, env, ["-com.apple.CoreData.SQLDebug", "1"])
            tables = sorted({m for m in re.findall(r"CoreData: sql: SELECT .*? FROM (Z[A-Z]+)", log)})
            print(f"\nTables read by the {label}: {', '.join(tables)}")
    finally:
        shutil.rmtree(work, ignore_errors=True)


main()
