#!/usr/bin/env python3
"""Merge Kokoro's bucketed models into multifunction Core ML packages.

Writes, into --out, for each stage whose separate packages are present:
- kokoro_decoder_pre_multifunction.mlpackage: one function per bucket
  (bucket_{N}s), from kokoro_decoder_pre_{N}s.mlpackage.
- kokoro_generator_fold[_poly]_multifunction.mlpackage: one function per bucket
  (bucket_{N}s), from kokoro_generator_fold[_poly]_{N}s.mlpackage. The fold halo
  metadata that FoldGeometry reads is copied, because the merge drops it.
- hybrid/hybrid_generator_multifunction.mlpackage: every row count's conv
  functions, prefixed r{rows}_, from hybrid/hybrid_generator_r{rows}.mlpackage.

The weights are stored once (decoder-pre 321 -> 65, folded 214 -> 45, hybrid
227 -> 38 MiB). The loaders in KokoroPipeline prefer separate packages when both
are present. prepare.sh runs this script.

Needs coremltools 8 with its native modules (e.g. Python 3.12):
    python3.12 -m venv .tmp/coremltools && .tmp/coremltools/bin/pip install coremltools==8.3.0
    .tmp/coremltools/bin/python -I Tools/ModelPublishing/Kokoro/merge_models.py \
        --models-dir ModelPacks/kokoro/coreml --out .tmp/merged
"""
from __future__ import annotations

import argparse
import re
from pathlib import Path

import coremltools as ct

HALO_KEY = "kokoro.fold.halo"


def buckets(models: Path, pattern: str) -> list[tuple[int, Path]]:
    regex = re.compile(pattern)
    return sorted((int(m.group(1)), p) for p in models.iterdir() if (m := regex.match(p.name)))


def merge_decoder_pre(models: Path, out: Path) -> None:
    members = buckets(models, r"^kokoro_decoder_pre_(\d+)s\.mlpackage$")
    if not members:
        return
    desc = ct.utils.MultiFunctionDescriptor()
    for seconds, path in members:
        desc.add_function(str(path.resolve()), src_function_name="main", target_function_name=f"bucket_{seconds}s")
    desc.default_function_name = f"bucket_{members[0][0]}s"
    target = out / "kokoro_decoder_pre_multifunction.mlpackage"
    ct.utils.save_multifunction(desc, str(target))
    print(f"{target.name}: {[f'bucket_{s}s' for s, _ in members]}")


def merge_folded(models: Path, out: Path, *, poly: bool) -> None:
    prefix = "kokoro_generator_fold_poly" if poly else "kokoro_generator_fold"
    members = buckets(models, rf"^{prefix}_(\d+)s\.mlpackage$")
    if not members:
        return
    halos = {ct.utils.load_spec(str(p)).description.metadata.userDefined[HALO_KEY] for _, p in members}
    if len(halos) != 1:
        raise SystemExit(f"Buckets disagree on {HALO_KEY}: {halos}")
    desc = ct.utils.MultiFunctionDescriptor()
    for seconds, path in members:
        desc.add_function(str(path.resolve()), src_function_name="main", target_function_name=f"bucket_{seconds}s")
    desc.default_function_name = f"bucket_{members[0][0]}s"
    target = out / f"{prefix}_multifunction.mlpackage"
    ct.utils.save_multifunction(desc, str(target))
    spec = ct.utils.load_spec(str(target))
    spec.description.metadata.userDefined[HALO_KEY] = halos.pop()
    (target / "Data/com.apple.CoreML/model.mlmodel").write_bytes(spec.SerializeToString())
    print(f"{target.name}: {[f'bucket_{s}s' for s, _ in members]}")


def merge_hybrid(models: Path, out: Path) -> None:
    source = models / "hybrid"
    members = buckets(source, r"^hybrid_generator_r(\d+)\.mlpackage$") if source.is_dir() else []
    if not members:
        return
    desc = ct.utils.MultiFunctionDescriptor()
    first = None
    for rows, path in members:
        for function in ct.utils.load_spec(str(path)).mlProgram.functions.keys():
            name = f"r{rows}_{function}"
            first = first or name
            desc.add_function(str(path.resolve()), src_function_name=function, target_function_name=name)
    desc.default_function_name = first
    (out / "hybrid").mkdir(parents=True, exist_ok=True)
    target = out / "hybrid" / "hybrid_generator_multifunction.mlpackage"
    ct.utils.save_multifunction(desc, str(target))
    print(f"{target.name}: rows {[r for r, _ in members]}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--models-dir", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    merge_decoder_pre(args.models_dir, args.out)
    merge_folded(args.models_dir, args.out, poly=False)
    merge_folded(args.models_dir, args.out, poly=True)
    merge_hybrid(args.models_dir, args.out)


if __name__ == "__main__":
    main()
