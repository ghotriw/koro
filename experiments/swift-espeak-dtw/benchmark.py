#!/usr/bin/env python3
"""Compare two SAF token timelines and optionally build an audio-linked HTML report."""
import argparse
import csv
import html
import json
import os
import random
import statistics
import time
from pathlib import Path


def load_tokens(path):
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, list):
        raise ValueError(f"{path}: expected a JSON token array")
    return data


def percentile(values, p):
    if not values:
        return 0.0
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, round((len(ordered) - 1) * p))]


def key(token):
    return (tuple(token.get("nsRange", [])), token.get("word", "").casefold())


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("reference", help="reference tokens.json, usually Echogarden dtw")
    ap.add_argument("candidate", help="candidate tokens.json")
    ap.add_argument("--sources", help="candidate .sources.json sidecar with interpolatedWordIndices")
    ap.add_argument("--audio", help="audio file to link into the HTML report")
    ap.add_argument("--html", dest="html_path", help="write an interactive HTML report")
    ap.add_argument("--csv", dest="csv_path", help="write per-word comparison CSV")
    ap.add_argument("--runtime-seconds", type=float, help="alignment wall time, measured externally")
    ap.add_argument("--peak-memory-mib", type=float, help="alignment peak RSS, measured externally")
    ap.add_argument("--annotation-random", type=int, default=0, help="include this many deterministic random words in HTML review")
    ap.add_argument("--annotation-worst", type=int, default=0, help="include this many largest-error words in HTML review")
    ap.add_argument("--random-seed", type=int, default=42, help="seed for reproducible annotation samples")
    ap.add_argument("--manual-labels", help="manual JSON annotations exported by the HTML review")
    args = ap.parse_args()
    t0 = time.perf_counter()
    ref, cand = load_tokens(args.reference), load_tokens(args.candidate)

    # Match in transcript order. This handles repeated words more reliably than
    # a dict lookup while allowing a few missing/extra tokens in either file.
    import difflib
    ref_words=[(i,x) for i,x in enumerate(ref) if any(ch.isalnum() for ch in x.get("word",""))]
    cand_words=[(i,x) for i,x in enumerate(cand) if any(ch.isalnum() for ch in x.get("word",""))]
    matcher = difflib.SequenceMatcher(
        a=[x.get("word", "").casefold() for _,x in ref_words],
        b=[x.get("word", "").casefold() for _,x in cand_words],
        autojunk=False,
    )
    pairs = []
    for i, j, n in matcher.get_matching_blocks():
        for k in range(n):
            ri,r=ref_words[i+k]; ci,c=cand_words[j+k]
            pairs.append((ri,ci,r,c))

    starts, ends, worst = [], [], []
    for _, _, r, c in pairs:
        ds = abs(float(r["startTime"]) - float(c["startTime"]))
        de = abs(float(r["endTime"]) - float(c["endTime"]))
        starts.append(ds); ends.append(de); worst.append(max(ds, de))

    indices = set()
    if args.sources:
        src = json.loads(Path(args.sources).read_text(encoding="utf-8"))
        indices = set(src.get("interpolatedWordIndices", []))
    interpolated = [(i, j, r, c) for i, j, r, c in pairs if j in indices]
    detected = [(i, j, r, c) for i, j, r, c in pairs if j not in indices]

    def values(rows, field):
        return [abs(float(r[field]) - float(c[field])) for _, _, r, c in rows]

    print(f"coverage: {len(pairs)}/{len(ref_words)} spoken reference words ({100*len(pairs)/max(1,len(ref_words)):.2f}%)")
    print(f"candidate spoken words: {len(cand_words)}; missing: {len(ref_words)-len(pairs)}; extra: {len(cand_words)-len(pairs)}")
    print(f"candidate intersections: {sum(cand[i]['endTime'] > cand[i+1]['startTime'] for i in range(len(cand)-1))}")
    print(f"candidate zero/negative intervals: {sum(x['endTime'] <= x['startTime'] for x in cand)}")
    for group, rows in (("all", pairs), ("event", detected), ("interpolated", interpolated)):
        print(f"{group} words: {len(rows)}")
        for field in ("startTime", "endTime"):
            v=values(rows,field)
            print(f"  {field}: P50={percentile(v,.50)*1000:.0f}ms P90={percentile(v,.90)*1000:.0f}ms "
                  f"P95={percentile(v,.95)*1000:.0f}ms P99={percentile(v,.99)*1000:.0f}ms max={max(v,default=0)*1000:.0f}ms "
                  f">250={sum(x>.25 for x in v)} >500={sum(x>.5 for x in v)} >1000={sum(x>1 for x in v)}")
        worst=[max(abs(float(r["startTime"])-float(c["startTime"])),abs(float(r["endTime"])-float(c["endTime"]))) for _,_,r,c in rows]
        print(f"  worst boundary: P50={percentile(worst,.50)*1000:.0f}ms P90={percentile(worst,.90)*1000:.0f}ms "
              f"P95={percentile(worst,.95)*1000:.0f}ms P99={percentile(worst,.99)*1000:.0f}ms max={max(worst,default=0)*1000:.0f}ms "
              f">250={sum(x>.25 for x in worst)} >500={sum(x>.5 for x in worst)} >1000={sum(x>1 for x in worst)}")
    if args.manual_labels:
        labels=json.loads(Path(args.manual_labels).read_text(encoding="utf-8"))
        print(f"manual annotations: {len(labels)} rows; metrics grouped by sample type")
        for group in ("random","worst","repeat","flagged"):
            group_labels=[x for x in labels if group in x.get("sampleTypes",[x.get("sampleType","flagged")])]
            if not group_labels:
                continue
            print(f"  {group}: {len(group_labels)} rows")
            for boundary, manual_key in (("startTime","manualStart"),("endTime","manualEnd")):
                suffix=boundary.removesuffix("Time").capitalize()
                usable=[x for x in group_labels if manual_key in x and "candidate"+suffix in x and "reference"+suffix in x]
                manual=[abs(float(x["candidate"+suffix])-float(x[manual_key])) for x in usable]
                reference=[abs(float(x["reference"+suffix])-float(x[manual_key])) for x in usable]
                if usable:
                    print(f"    {boundary}: Swift P50={percentile(manual,.5)*1000:.0f}ms "
                          f"P90={percentile(manual,.9)*1000:.0f}ms max={max(manual)*1000:.0f}ms; "
                          f"Echogarden P50={percentile(reference,.5)*1000:.0f}ms "
                          f"P90={percentile(reference,.9)*1000:.0f}ms max={max(reference)*1000:.0f}ms")
    if args.runtime_seconds is not None: print(f"alignment runtime: {args.runtime_seconds:.2f}s")
    if args.peak_memory_mib is not None: print(f"alignment peak RSS: {args.peak_memory_mib:.1f} MiB")
    print(f"report generation: {time.perf_counter()-t0:.2f}s")

    records=[]
    for ri,ci,r,c in pairs:
        records.append({"index":ci,"word":c.get("word",""),"nsRange":c.get("nsRange",[]),"refStart":r["startTime"],"candidateStart":c["startTime"],
                        "startDelta":abs(r["startTime"]-c["startTime"]),"refEnd":r["endTime"],
                        "candidateEnd":c["endTime"],"endDelta":abs(r["endTime"]-c["endTime"]),
                        "interpolated":ci in indices})
    if args.csv_path:
        with open(args.csv_path,"w",encoding="utf-8",newline="") as f:
            writer=csv.DictWriter(f,fieldnames=list(records[0]) if records else ["word"])
            writer.writeheader();writer.writerows(records)
    if args.html_path:
        audio_src=html.escape(os.path.relpath(Path(args.audio).resolve(), Path(args.html_path).resolve().parent),quote=True) if args.audio else ""
        sample_kind={}
        if args.annotation_worst>0 or args.annotation_random>0:
            worst_order=sorted(range(len(records)),key=lambda i:max(records[i]["startDelta"],records[i]["endDelta"]),reverse=True)
            for i in worst_order[:max(0,args.annotation_worst)]: sample_kind.setdefault(i,set()).add("worst")
            available=list(range(len(records)))
            random.Random(args.random_seed).shuffle(available)
            for i in available[:max(0,args.annotation_random)]: sample_kind.setdefault(i,set()).add("random")
            selected=set(sample_kind)
        else:
            selected=None
        rows=[]
        for record_index,rec in sorted(enumerate(records),key=lambda p:max(p[1]["startDelta"],p[1]["endDelta"]),reverse=True):
            delta=max(rec["startDelta"],rec["endDelta"])
            if selected is not None:
                if record_index not in selected: continue
            elif delta < .25:
                break
            w=html.escape(rec["word"])
            seek=max(0,rec["candidateStart"]-1.5)
            if args.audio:
                word_attr=html.escape(rec["word"],quote=True)
                range_attr=html.escape(json.dumps(rec["nsRange"]),quote=True)
                kinds=sample_kind.get(record_index,{"flagged"})
                kind_text=", ".join(sorted(kinds))
                kinds_attr=html.escape(json.dumps(sorted(kinds)),quote=True)
                rows.append(f'<tr data-word="{word_attr}" data-range="{range_attr}" data-sample-types="{kinds_attr}" data-candidate-start="{rec["candidateStart"]:.6f}" data-candidate-end="{rec["candidateEnd"]:.6f}" data-reference-start="{rec["refStart"]:.6f}" data-reference-end="{rec["refEnd"]:.6f}">'
                            f'<td>{w}</td><td>{kind_text}</td><td>{rec["candidateStart"]:.2f}s</td><td>{rec["refStart"]:.2f}s</td>'
                            f'<td>{rec["startDelta"]*1000:.0f}ms</td><td>{rec["endDelta"]*1000:.0f}ms</td>'
                            f'<td>{"interpolated" if rec["interpolated"] else "event"}</td>'
                            f'<td><button onclick="playAt({seek:.3f})">Listen</button></td>'
                            f'<td><button onclick="markBoundary(this,\'start\')">Mark</button><input aria-label="Manual start for {w}" data-manual="start" type="number" step="0.01"></td>'
                            f'<td><button onclick="markBoundary(this,\'end\')">Mark</button><input aria-label="Manual end for {w}" data-manual="end" type="number" step="0.01"></td></tr>')
            else:
                rows.append(f'<tr><td>{w}</td><td>{rec["candidateStart"]:.2f}s</td><td>{rec["refStart"]:.2f}s</td>'
                        f'<td>{rec["startDelta"]*1000:.0f}ms</td><td>{rec["endDelta"]*1000:.0f}ms</td>'
                        f'<td>{"interpolated" if rec["interpolated"] else "event"}</td>'
                        f'<td><button onclick="playAt({seek:.3f})">Listen</button></td></tr>')
        player=f'<audio id="audio" controls src="{audio_src}"></audio>' if args.audio else "Audio not attached."
        manual=('<p>Mark the actual spoken start and end while listening, then export labels. Sample types can overlap: random, worst, or flagged.</p>'
                '<button onclick="exportLabels()">Download manual labels</button>') if args.audio else ""
        sample_header='<th>Sample</th>' if args.audio else ""
        extra_headers='<th>Manual start</th><th>Manual end</th>' if args.audio else ""
        word_header='<th>Word</th>'
        page='''<!doctype html><meta charset="utf-8"><title>Alignment benchmark</title>
<style>body{font:14px system-ui;margin:2rem}table{border-collapse:collapse}td,th{padding:.4rem .7rem;border-bottom:1px solid #ddd;text-align:left}tr:hover{background:#f3f6fa}input{width:6rem}</style>
<h1>Alignment benchmark</h1><p>Rows show selected annotation words or words with at least 250 ms difference.</p>'''+player+manual+f'''<table><thead><tr>{word_header}{sample_header}<th>Candidate</th><th>Reference</th><th>Start Δ</th><th>End Δ</th><th>Source</th><th></th>{extra_headers}</tr></thead><tbody>''' + "".join(rows) + '''</tbody></table>
<script>function playAt(t){let a=document.getElementById('audio');if(!a)return;a.currentTime=t;a.play()}
function markBoundary(button,which){let a=document.getElementById('audio');let input=button.parentElement.querySelector('[data-manual="'+which+'"]');if(a&&input)input.value=a.currentTime.toFixed(3)}
function exportLabels(){let labels=[...document.querySelectorAll('tr[data-word]')].map(r=>{let x={word:r.dataset.word,nsRange:JSON.parse(r.dataset.range),sampleTypes:JSON.parse(r.dataset.sampleTypes),candidateStart:Number(r.dataset.candidateStart),candidateEnd:Number(r.dataset.candidateEnd),referenceStart:Number(r.dataset.referenceStart),referenceEnd:Number(r.dataset.referenceEnd)};for(let k of ['start','end']){let v=r.querySelector('[data-manual="'+k+'"]').value;if(v!=='')x['manual'+k[0].toUpperCase()+k.slice(1)]=Number(v)}return x}).filter(x=>x.manualStart!==undefined||x.manualEnd!==undefined);let b=new Blob([JSON.stringify(labels,null,2)],{type:'application/json'});let u=URL.createObjectURL(b);let a=document.createElement('a');a.href=u;a.download='manual-alignment-labels.json';a.click();URL.revokeObjectURL(u)}</script>'''
        Path(args.html_path).write_text(page,encoding="utf-8")
        print(f"HTML report: {args.html_path} ({len(rows)} review words)")


if __name__ == "__main__":
    main()
