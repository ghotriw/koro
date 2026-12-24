"""Make a run folder (source.wav, text.txt, truth.json) from a recording of the Buckeye Corpus.

The interviewer and the masked names are cut out, or stay with --raw as speech the text does not have. The corpus has
no punctuation: a comma is put at silences over 0.4 s and a full stop where the interviewer spoke. The licence of the
corpus forbids passing it on: keep the folders out of Git.
"""
import argparse
import json
import re
from pathlib import Path

import numpy as np
from scipy.io import wavfile


def labels(path):
    """[label, start, end]; a label starts where the one before it ends"""
    result, start = [], 0.0
    for line in path.read_text(errors="replace").split("#", 1)[1].strip().split("\n"):
        found = re.match(r"\s*([\d.]+)\s+\d+\s+([^;]*)", line)
        if found:
            end = max(start, float(found[1]))
            result.append((found[2].strip(), start, end))
            start = end
    return result


def spoken(label):
    """The word a label stands for, or None. A word drawn out or said laughing counts."""
    if label[:1] not in "<{":
        return label if re.search("[a-z0-9]", label, re.I) else None
    found = re.match(r"<(?:EXT|HES|LAUGH)-([A-Za-z'\-]+)>$", label)
    return found[1] if found else None


def convert(recording, out, raw):
    name = recording.name
    rate, audio = wavfile.read(recording / f"{name}.wav")
    marks = labels(recording / f"{name}.words")
    places = [index for index, mark in enumerate(marks) if spoken(mark[0])]
    parts, truth, text = [], [], ""
    samples, pending, silence = 0, "", 0.0
    for label, start, end in marks[places[0] : places[-1] + 1]:
        foreign = re.match("<(IVER|EXCLUDE|NOISE|UNKNOWN)", label)
        time = samples / rate
        if raw or not foreign:
            parts.append(audio[round(start * rate) : round(end * rate)])
            samples += len(parts[-1])
        if foreign:
            pending = "." if foreign[1] == "IVER" else pending or ","
            continue
        word = spoken(label)
        if word is None:
            if label.startswith(("<SIL", "<VOCNOISE")):
                silence += end - start
            continue
        if text:
            text += ".\n\n" if pending == "." else ", " if pending or silence >= 0.4 else " "
        if not text or text.endswith("\n"):
            word = word[:1].upper() + word[1:]
        truth.append({"location": len(text), "length": len(word), "time": time, "pause": round(silence, 3)})
        text += word
        pending, silence = "", 0.0
    out.mkdir(parents=True, exist_ok=True)
    wavfile.write(out / "source.wav", rate, np.concatenate(parts))
    (out / "text.txt").write_text(text + ".")
    (out / "truth.json").write_text(json.dumps(truth))
    print(out.name, len(truth), "words", round(samples / rate), "s")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("recording", type=Path, help="a folder of the corpus, such as s0101a")
    parser.add_argument("out", type=Path)
    parser.add_argument("--raw", action="store_true", help="leave the interviewer in")
    args = parser.parse_args()
    convert(args.recording, args.out, args.raw)
