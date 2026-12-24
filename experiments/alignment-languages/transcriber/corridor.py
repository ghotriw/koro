"""Correct today's alignment with what SpeechTranscriber heard, and compare the ways to do it.

Every run folder needs source.wav, text.txt, truth.json, heard.json (`AlignmentLanguages hear`) and
the output of `AlignmentLanguages dump`. Without truth.json the starts of judge.json (judge.py) are the truth.
"""
import argparse
import difflib
import json
import re
from pathlib import Path

import numba
import numpy as np

WORD = re.compile(r"[^\W_]+(?:['’][^\W_]+)*")
JUDGE_LATE = 0.049  # the judge puts a start this much later than people do, measured on Buckeye


def plain(word):
    return word.lower().replace("’", "'")


def read_heard(path):
    """[word, start, end]; inside a run of several words only the outer times are known"""
    result = []
    for text, start, end in json.loads(Path(path).read_text()):
        found = WORD.findall(text)
        for index, word in enumerate(found):
            first, last = index == 0, index == len(found) - 1
            result.append((plain(word), start if first else None, end if last else None))
    return result


def match(words, heard):
    """Pairs (word, heard word) inside runs of three equal words or more"""
    matcher = difflib.SequenceMatcher(None, [plain(word) for word in words], [word[0] for word in heard], autojunk=False)
    return [(a + i, b + i) for a, b, size in matcher.get_matching_blocks() if size >= 3 for i in range(size)]


class Run:
    def __init__(self, folder):
        folder = Path(folder)
        words = json.loads((folder / "koro.json").read_text())
        self.name = folder.name
        self.words = [word["text"] for word in words]
        self.row = np.array([word["row"] for word in words])
        self.dtw = np.array([word["start"] for word in words])
        self.ref, self.src = (np.fromfile(folder / f"{k}.f32", np.float32).reshape(-1, 13) for k in ("ref", "src"))
        heard = read_heard(folder / "heard.json")
        self.start, self.end = np.full(len(words), np.nan), np.full(len(words), np.nan)
        pairs = match(self.words, heard)
        for i, j in pairs:
            self.start[i] = np.nan if heard[j][1] is None else heard[j][1]
            self.end[i] = np.nan if heard[j][2] is None else heard[j][2]
        self.matched = len(pairs) / len(words)
        truth = folder / "truth.json"
        if truth.exists() and json.loads(truth.read_text()):
            times = {word["location"]: word["time"] for word in json.loads(truth.read_text())}
            self.truth = np.array([times.get(word["location"], np.nan) for word in words])
        else:
            judged = json.loads((folder / "judge.json").read_text())
            self.truth = np.array([np.nan if time is None else time for time in judged]) - JUDGE_LATE

    def errors(self, starts):
        return np.abs(starts - self.truth)[~np.isnan(self.truth)]


@numba.njit(cache=True)
def dtw(ref, src, lower, upper, offsets, moves):
    """The fine DTW of the app inside lower...upper of every row; the first source frame of every row"""
    rows, size = ref.shape
    width = 0
    for i in range(rows):
        width = max(width, upper[i] - lower[i] + 1)
    far = np.float32(1e30)
    previous, current = np.full(width, far, np.float32), np.full(width, far, np.float32)
    for i in range(rows):
        low = lower[i]
        above_low, above_high = (lower[i - 1], upper[i - 1]) if i else (0, -1)
        left = far
        for j in range(low, upper[i] + 1):
            cost = np.float32(0)
            for k in range(1, size):  # as in the app, without the loudness
                cost += (src[j, k] - ref[i, k]) ** 2
            cost = np.float32(np.sqrt(cost))
            diagonal = up = far
            if i:
                if above_low <= j - 1 <= above_high:
                    diagonal = previous[j - 1 - above_low]
                if above_low <= j <= above_high:
                    up = previous[j - above_low]
            elif j == low:
                diagonal = np.float32(0)
            if diagonal <= up and diagonal <= left:
                best, move = diagonal, 0
            elif up <= left:
                best, move = up, 1
            else:
                best, move = left, 2
            left = best + cost
            current[j - low] = left
            moves[offsets[i] + j - low] = move
        previous, current = current, previous
    path = np.zeros(rows, np.int64)
    i, j = rows - 1, upper[-1]
    while i >= 0:
        path[i] = j
        move = moves[offsets[i] + j - lower[i]]
        i -= move < 2
        j -= move != 1
    return path


def limits(run, early, late):
    """The frames allowed for every row. An anchor limits its own row; a path never goes back, so it limits the rest."""
    rows, frames = len(run.ref), len(run.src)
    known = np.flatnonzero(~np.isnan(run.start) & ~np.isnan(run.end))
    row, first = np.unique(run.row[known], return_index=True)
    known = known[first]
    lower, upper = np.zeros(rows), np.full(rows, frames - 1.0)
    lower[row], upper[row] = (run.start[known] - early) * 100, (run.end[known] + late) * 100
    lower = np.maximum.accumulate(lower)
    upper = np.minimum.accumulate(upper[::-1])[::-1]
    lower = np.clip(lower, 0, frames - 1).astype(np.int64)
    upper = np.maximum.accumulate(np.maximum(np.clip(upper, 0, frames - 1).astype(np.int64), lower))
    lower[0], upper[-1] = 0, frames - 1
    lower[1:] = np.minimum(lower[1:], upper[:-1] + 1)  # neighbouring rows have to touch
    return np.minimum.accumulate(lower[::-1])[::-1], upper


def corridor(run, early=0.2, late=0.0):
    lower, upper = limits(run, early, late)
    sizes = upper - lower + 1
    offsets = np.concatenate([[0], np.cumsum(sizes)[:-1]])
    if sizes.sum() > 3e9:
        raise MemoryError(f"{run.name}: {sizes.sum():.2g} cells")
    path = dtw(run.ref, run.src, lower, upper, offsets, np.zeros(sizes.sum(), np.int8))
    return path[run.row] / 100


def replaced(run, early=0.4, late=0.1):
    """The heard start for the words DTW put away from where they were heard"""
    away = (run.dtw < run.start - early) | (run.dtw > run.end + late)
    return np.where(away, run.start, run.dtw)


def heard_only(run):
    known = np.flatnonzero(~np.isnan(run.start))
    return np.interp(run.row, run.row[known], run.start[known]) if len(known) > 1 else run.dtw


def report(name, runs, method):
    starts = [method(run) for run in runs]
    after = np.concatenate([run.errors(start) for run, start in zip(runs, starts)])
    before = np.concatenate([run.errors(run.dtw) for run in runs])
    shares = " ".join(f"{100 * (after > limit).mean():6.2f}%" for limit in (0.2, 0.5, 1, 3))
    fixed, broken = ((before > 0.5) & (after <= 0.5)).sum(), ((before <= 0.5) & (after > 0.5)).sum()
    print(f"{name:18} {1000 * np.median(after):5.0f} ms {shares}  {fixed:5} {broken:5}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("folders", nargs="+")
    parser.add_argument("--early", type=float, default=0.2)
    parser.add_argument("--late", type=float, default=0.0)
    args = parser.parse_args()
    runs = [Run(folder) for folder in args.folders]
    print(sum(len(run.errors(run.dtw)) for run in runs), "words,", f"{100 * np.mean([r.matched for r in runs]):.0f}% heard")
    print(f"{'':18} median     >0.2 s  >0.5 s    >1 s    >3 s  fixed broken")
    report("DTW", runs, lambda run: run.dtw)
    report("transcriber only", runs, heard_only)
    report("replaced", runs, replaced)
    report("corridor", runs, lambda run: corridor(run, args.early, args.late))
