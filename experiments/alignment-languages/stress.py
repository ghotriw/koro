"""Make a recording harder, closer to a narrator, and move its true word times along.

Effects: pauses (0.3 to 2.5 s after half of the punctuation, or before 8 % of all words with --anywhere), pace
(drifts by up to 15 %, with the pitch), echo (a room) and noise (15 dB below the speech). A seed gives every effect
its own random numbers, so the pauses of one seed are the same whatever else is on.
"""
import argparse
import json
import re
import shutil
import warnings
from pathlib import Path

import numpy as np
from scipy.io import wavfile

EFFECTS = ("pauses", "pace", "echo", "noise")
parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
parser.add_argument("source", type=Path)
parser.add_argument("out", type=Path)
parser.add_argument("--effects", default=",".join(EFFECTS), help="comma-separated, all by default")
parser.add_argument("--anywhere", action="store_true", help="pause before any word, not only after punctuation")
parser.add_argument("--seed", type=int, default=7)
parser.add_argument("--intro", type=Path, help="a run folder: 15 s of its speech go in front")
args = parser.parse_args()
effects = set(args.effects.split(","))
if not effects <= set(EFFECTS):
    parser.error(f"effects are {', '.join(EFFECTS)}")
random = {name: np.random.default_rng([args.seed, index]) for index, name in enumerate(EFFECTS)}

warnings.filterwarnings("ignore", category=wavfile.WavFileWarning)
args.out.mkdir(parents=True, exist_ok=True)
rate, audio = wavfile.read(args.source / "source.wav")
audio = audio.astype(np.float64)
if audio.ndim > 1:
    audio = audio[:, 0]
audio /= np.abs(audio).max()
truth = json.loads((args.source / "truth.json").read_text())
text = (args.source / "text.txt").read_text().encode("utf-16-le")


def pauses_before(word):
    chance = random["pauses"].random()
    if "pauses" not in effects:
        return False
    if args.anywhere:
        return chance < 0.08
    before = text[: 2 * word["location"]].decode("utf-16-le").rstrip(" \n\"'“‘(")
    if re.search(r"\b(Mr|Mrs|Dr|St)\.$", before):
        return False
    return before[-1:] in tuple(".,;:!?—–”’") and chance < 0.5


cuts = [int(word["time"] * rate) for word in truth] + [len(audio)]
pieces, position, pace = [audio[: cuts[0]]], cuts[0], 1.0
for word, start, end in zip(truth, cuts, cuts[1:]):
    word["paused"] = bool(pauses_before(word))
    seconds = random["pauses"].uniform(0.3, 2.5)
    word["pause"] = round(seconds, 3) if word["paused"] else 0
    if word["paused"]:
        pieces.append(np.zeros(int(seconds * rate)))
        position += len(pieces[-1])
    piece = audio[start:end]
    if "pace" in effects and len(piece) > 1:
        pace = float(np.clip(pace + random["pace"].normal(0, 0.02), 0.85, 1.15))
        length = max(1, int(len(piece) / pace))
        piece = np.interp(np.linspace(0, len(piece) - 1, length), np.arange(len(piece)), piece)
    word["time"] = position / rate
    pieces.append(piece)
    position += len(piece)
speech = np.concatenate(pieces)

if args.intro:
    other_rate, other = wavfile.read(args.intro / "source.wav")
    other = other.astype(np.float64)[60 * other_rate : 75 * other_rate]
    other = np.interp(np.arange(15 * rate) * other_rate / rate, np.arange(len(other)), other / np.abs(other).max())
    speech = np.concatenate([other, speech])
    for word in truth:
        word["time"] += 15

if "echo" in effects:
    tail = int(0.25 * rate)
    room = np.exp(-np.arange(tail) / (0.06 * rate)) * random["echo"].normal(0, 1, tail)
    room[0] = 8
    size = len(speech) + tail
    speech = np.fft.irfft(np.fft.rfft(speech, size) * np.fft.rfft(room, size), size)[: len(speech)]
    speech /= np.abs(speech).max()
if "noise" in effects:
    level = np.sqrt(np.mean(speech[np.abs(speech) > 0.02] ** 2))
    speech = speech + random["noise"].normal(0, level * 10 ** (-15 / 20), len(speech))
speech *= 0.9 / np.abs(speech).max()
wavfile.write(args.out / "source.wav", rate, (speech * 32767).astype(np.int16))
(args.out / "truth.json").write_text(json.dumps(truth))
shutil.copy(args.source / "text.txt", args.out / "text.txt")
