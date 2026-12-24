"""Judge a recording without hand labels: CTC alignment with wav2vec2, which shares nothing with eSpeak-NG or Apple.

Writes judge.json, the start of every word of koro.json in seconds, or null. Needs PyTorch and Transformers, and
downloads facebook/wav2vec2-base-960h (English only) on the first run.
"""
import json
import sys
from pathlib import Path

import numba
import numpy as np
import torch
from scipy.io import wavfile
from transformers import Wav2Vec2ForCTC

from corridor import match

SYMBOLS = ["<pad>", "<s>", "</s>", "<unk>", "|", *"ETAONIHSRDLUMWCFGYPBVK'XJQZ"]
INDEX = {symbol: index for index, symbol in enumerate(SYMBOLS)}
HOP = 320  # samples of 16 kHz a frame


def probabilities(path, model, device):
    """Log probabilities of every symbol, 50 frames a second; read in pieces of 15 s with 2 s around them"""
    rate, audio = wavfile.read(path)
    assert rate == 16000, "16 kHz only"
    audio = audio.astype(np.float32) / 32768
    piece, around, parts = 15 * rate, 2 * rate, []
    for start in range(0, len(audio), piece):
        first = max(0, start - around)
        part = audio[first : start + piece + around]
        if len(part) < 800:
            break
        part = (part - part.mean()) / (part.std() + 1e-5)
        with torch.no_grad():
            logits = model(torch.from_numpy(part)[None].to(device)).logits[0].float()
        frames = min(piece, len(audio) - start) // HOP
        kept = torch.log_softmax(logits, -1).cpu().numpy()[(start - first) // HOP :][:frames]
        parts.append(np.pad(kept, ((0, frames - len(kept)), (0, 0)), mode="edge"))
    return np.concatenate(parts)


def read_words(scores):
    """What the model hears by itself: [word, first frame, end frame]"""
    result, word, start, previous = [], "", 0, 0
    for frame, symbol in enumerate(scores.argmax(1)):
        if symbol != previous and symbol == INDEX["|"]:
            if word:
                result.append((word.lower(), start, frame))
            word = ""
        elif symbol != previous and symbol > INDEX["|"]:
            start = start if word else frame
            word += SYMBOLS[symbol]
        previous = symbol
    return result


@numba.njit(cache=True)
def viterbi(scores, symbols, lower, upper, offsets, moves):
    """First frame of every symbol on the best path, each kept inside lower...upper"""
    count, none = len(symbols), -1e18
    width = 0
    for s in range(count):
        width = max(width, upper[s] - lower[s] + 1)
    before, last, current = np.full(width, none), np.full(width, none), np.full(width, none)
    for s in range(count):
        for t in range(lower[s], upper[s] + 1):
            best, move = none, 0
            if t > lower[s]:
                best = current[t - 1 - lower[s]]
            if s and lower[s - 1] <= t - 1 <= upper[s - 1] and last[t - 1 - lower[s - 1]] > best:
                best, move = last[t - 1 - lower[s - 1]], 1
            if s > 1 and symbols[s] and symbols[s] != symbols[s - 2] and lower[s - 2] <= t - 1 <= upper[s - 2]:
                if before[t - 1 - lower[s - 2]] > best:
                    best, move = before[t - 1 - lower[s - 2]], 2
            if t == 0 and s < 2:
                best, move = 0.0, 1
            current[t - lower[s]] = best + scores[t, symbols[s]]
            moves[offsets[s] + t - lower[s]] = move
        before, last, current = last, current, before
    first = np.full(count, -1)
    s, t = count - 1, upper[count - 1]
    while t >= 0 and s >= 0:
        first[s] = t
        s -= moves[offsets[s] + t - lower[s]]
        t -= 1
    return first


def judge(folder, model, device):
    words = [word["text"] for word in json.loads((folder / "koro.json").read_text())]
    scores = probabilities(folder / "source.wav", model, device)
    frames = len(scores)
    own = read_words(scores)
    anchors = {i: own[j][1] for i, j in match(words, own)}
    symbols, owner = [0], [-1]
    for index, word in enumerate(words):
        letters = [INDEX[c] for c in word.upper().replace("’", "'") if c in INDEX]
        if letters and not any(c.isdigit() for c in word):
            for letter in [*letters, INDEX["|"]]:
                symbols += [letter, 0]
                owner += [index, -1]
    lower, upper, seen = np.zeros(len(symbols)), np.full(len(symbols), frames - 1.0), set()
    for place, index in enumerate(owner):
        if index in anchors and index not in seen:
            lower[place], upper[place] = anchors[index] - 40, anchors[index] + 40
            seen.add(index)
    lower = np.clip(np.maximum.accumulate(lower), 0, frames - 1).astype(np.int64)
    upper = np.clip(np.minimum.accumulate(upper[::-1])[::-1], 0, frames - 1).astype(np.int64)
    upper = np.maximum.accumulate(np.clip(np.maximum(upper, lower + 60), None, frames - 1))
    upper[-1] = frames - 1
    sizes = upper - lower + 1
    offsets = np.concatenate([[0], np.cumsum(sizes)[:-1]])
    first = viterbi(scores, np.array(symbols), lower, upper, offsets, np.zeros(sizes.sum(), np.int8))
    starts = [None] * len(words)
    for place, index in enumerate(owner):
        if index >= 0 and starts[index] is None and first[place] >= 0:
            starts[index] = float(first[place]) * HOP / 16000
    (folder / "judge.json").write_text(json.dumps(starts))
    print(folder.name, f"{100 * len(anchors) / len(words):.0f}% of the words read by the judge itself", flush=True)


if __name__ == "__main__":
    device = "mps" if torch.backends.mps.is_available() else "cpu"
    model = Wav2Vec2ForCTC.from_pretrained("facebook/wav2vec2-base-960h").to(device).eval()
    for folder in sys.argv[1:]:
        judge(Path(folder), model, device)
