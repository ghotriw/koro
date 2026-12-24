# Alignment with other accents and languages

Measured on 24 December 2026 on a Mac. Alignment always speaks its reference with the eSpeak-NG voice `en-us`.
The questions: does a British voice align British recordings better, and what stops other languages?

## Method

Apple voices report when each word starts, which gives a truth that does not depend on eSpeak-NG. A recording made
with such a voice is aligned with several eSpeak-NG voices, and the start of each word is compared with the truth.
`stress.py` makes recordings harder: pauses, a drifting pace, room echo and noise, each on its own or together.

These are synthetic voices, not narrators. The results rank the eSpeak-NG voices and find failures; they do not
promise the same accuracy on an audiobook. Only words that Koro and Apple begin at the same place in the text are
compared, so every result needs the share of words compared next to it. Apple leaves out markers now and then: a block of seven or eight words
in German and in French has a wrong truth, which is the whole share over 0.5 s there.

## The eSpeak-NG voice for English does not matter

The British voices are `en` and `en-GB-x-rp`; there is no voice named `en-gb`. Share of words more than 0.5 s off,
seven recordings of 1000 to 1250 words (five British, one Irish, one American):

| Recordings | `en-us` | `en` | `en-GB-x-rp` |
|---|---:|---:|---:|
| As spoken | 0.0 % | 0.0 % | 0.0 % |
| Pauses after punctuation, pace, echo, noise | 1.1 % | 1.2 % | 1.0 % |

The median error is 12 to 42 ms and the same for all three voices. Australian, South African and Indian voices give
the same picture. With pauses in the middle of phrases, which narrators rarely make, `en` was ahead of `en-us`
(7.8 % against 9.4 %), for the American recording too, so this is not the accent.

## Long pauses are the main source of errors

Four recordings, `en-us`, three random placements of pauses of 0.3 to 2.5 s after punctuation. Share of words more
than 0.5 s off:

| Effects | After a pause (902 words) | Other words |
|---|---:|---:|
| Pace, echo or noise without pauses | | 0.0 % |
| Pauses | 1.4 % | 0.1 % |
| Pauses and echo | 4.1 % | 0.5 % |
| Pauses and noise | 5.9 % | 0.2 % |
| All | 7.4 % | 0.3 % |

Nearly all of these words start too early, by the whole pause: the word is marked while the narrator is silent.

**The cause.** eSpeak-NG is silent for only 140 ms after a comma. To cover a pause of a second, DTW repeats one frame
of the reference, and any quiet frame serves: the real pause, or the closure of a "t" or the gap before the next word
a little later. In 166 of the 170 errors the pause went to another quiet frame, typically 80 to 140 ms after the
start of the word, which leaves the start of the word on the wrong side of the pause. Noise and echo make the choice
worse. Where eSpeak-NG is silent for more than 250 ms, 1 % of the words are off.

**What does not help.** Taking the last frame of a stretch instead of the first changes almost nothing. Adding the
loudness (the zeroth cepstral coefficient, which `distance` leaves out) makes noisy recordings much worse. Taking the
first phoneme instead of the word event changes nothing, because they coincide after a pause.

**What helps.** eSpeak-NG reports its own pauses (`_:` phonemes). Two ways to use them:

| Method | After a pause > 0.5 s | All words > 0.2 s |
|---|---:|---:|
| Now | 7.3 % | 1.80 % |
| A penalty of 10 % for repeating a frame outside a pause | 4.1 % | 1.35 % |
| A penalty of 30 % | 2.0 % | 1.58 % |
| Correction after the match | 0.8 % | 1.35 % |

The correction: when eSpeak-NG pauses right before a word and a stretch of at least 0.25 s begins within 0.3 s of its
start, that stretch is the pause, and the word starts after it. On eight recordings and placements it was not
designed on, Spanish and French included, it brought 6.0 % down to 2.0 % and improved every one. Clean recordings do
not change.

**What is left.** Pauses where the text has no punctuation: eSpeak-NG has no pause there, about 46 % of such words are
off, and neither method helps. Unrelated speech before the text, such as 15 s of a publisher's announcement, moves
words at the beginning by up to 20 s.

## Real narrators

Two audiobook chapters and a podcast with two speakers, kept out of the repository. There is no exact truth, so two
witnesses are used: `SpeechTranscriber`, which runs on the Mac and gives word times (checked against known times it is
about 0.1 s off, and unreliable for the start of a word after a pause), and the loudness of the recording. A word
counts as wrong when it starts more than 0.5 s outside the word the transcriber heard.

| Recording | Words | `en-us` | `en` | `en-GB-x-rp` |
|---|---:|---:|---:|---:|
| The Letters from No One, 25 min | 3737 | 0.11 % | 0.08 % | 0.11 % |
| An Unexpected Party, 56 min | 8473 | 1.53 % | 1.40 % | 1.97 % |
| Talking About Colours, 6 min podcast | 746 | 15.7 % | 15.8 % | 15.2 % |

The voice does not matter here either.

**The pause correction above must not be used as it is.** Of the 76 words it moves in An Unexpected Party, 41 cross
speech, not silence. Moving a word only when at least 80 % of the way is silent is safe: it changed 9 and 28 words in
the two chapters, and none of the 35 the transcriber could judge went past its word. That is 0.3 % of the words, so the
synthetic recordings overstated the problem: 0.5 and 1.3 % of the words of the two chapters start in silence.

The larger errors are of another kind. In An Unexpected Party they come in 64 places, 28 of them of several words, and
52 of the 64 are early. The longest pause nearby is 0.87 s against 0.47 s elsewhere. In the podcast one place holds 52 words. Their cause is not known yet.

## Other languages

Median error and share over 0.5 s on clean recordings of 180 to 400 s:

| Language | `en-us` | Own voice | Words compared | What stops it |
|---|---:|---:|---:|---|
| Spanish | 39 ms, 0.5 % | 35 ms, 0.4 % | 100 % | Nothing |
| German | 18 ms, 1.9 % | 14 ms, 1.9 % | 100 % | Nothing; see the note on markers |
| French | 39 ms, 1.6 % | 19 ms, 1.6 % | 100 % | Nothing; see the note on markers |
| Russian | 25 s, 91 % | 34 ms, 5.5 % | 100 % | The voice: `en-us` spells the letters. Many of the errors left follow a one-letter preposition |
| Ukrainian | 15 s, 93 % | 22 ms, 3.9 % | 100 % | The voice, and the same errors |
| Hebrew | 21 s, 100 % | 38 ms, 0.0 % | 89 % | The voice |
| Arabic | 73 s, 100 % | 84 ms, 2.2 % | 71 % | The voice |
| Hindi | refused | refused; 36 ms, 4.1 % once words are split right | 60 % | The voice and the word pattern |
| Chinese | 17 s, 95 % | 105 ms, 0.0 % | 11 % | The voice; a "word" is a whole clause |
| Thai | 83 s, 99 % | refused; 95 ms, 19.6 % once words are split right | 12 % | The voice, the word pattern, no spaces |
| Japanese | 32 s, 96 % | 4.6 s, 68 % | 10 % | eSpeak-NG cannot read kanji |

In English 93 to 99 % of the words were compared. Below about 90 % the numbers say little about the words left out.

## What in the code assumes English

- `ESpeakReferenceSynthesizer.synthesize` has `voice: "en-us"` as a default, and `BookAlignment.run` never passes
  another. A book's language is stored in `Folder.language` and is not used.
- `words()` in `AlignmentCore.swift` takes letters and digits but not combining marks (`\p{M}`). Hindi and Thai fall
  into single letters. In text stored decomposed (NFD), `é` ends a word too: 61 of 576 French words were cut.
  Adding `\p{M}` fixed all three and left the British recording unchanged.
- Words are found by spaces and punctuation, so Chinese, Japanese and Thai get one highlight per clause.
- `align` refused only when eSpeak-NG reported fewer than 80 % of the words. When `en-us` spells Cyrillic there are too
  many events, not too few, so nothing was refused and the timings were silently wrong. The number of events alone does
  not show it: ordinary text full of large numbers has up to 8 events a word. The share of words of letters read in
  three pieces or more does. It is 0 % in English, Spanish, German and French and in texts of numbers, addresses and
  code, 11 % in a list of names such as "Nguyễn", and 75 to 90 % in Russian, Ukrainian, Hebrew, Arabic, Chinese and
  Japanese, 20 % in Thai. `align` now refuses above 15 %.

The features and DTW themselves assume nothing about the language.

## Repeat it

```sh
swift build -c release --package-path experiments/alignment-languages
bench=experiments/alignment-languages/.build/release/AlignmentLanguages
$bench voices en-GB
$bench speak com.apple.voice.compact.en-GB.Daniel text.txt runs/daniel
python3 experiments/alignment-languages/stress.py runs/daniel runs/daniel-hard --effects pauses,noise --seed 1
$bench align runs/daniel-hard en-us en en-GB-x-rp
```

`align` prints the recording, the voice, the true words, aligned words, words compared, eSpeak-NG events, words
without an event, the median, 90th, 95th percentile and largest error in ms, the share over 0.2 s and 0.5 s, and the
median signed error in ms. `OUTLIERS=1` lists the words more than 0.4 s off. `stress.py` needs NumPy and SciPy.

The texts were the passages of MisakiKit's `prose.tsv` for English and the Universal Declaration of Human Rights
from NLTK's `udhr2` for the rest.
