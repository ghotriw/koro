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
52 of the 64 are early. The longest pause nearby is 0.87 s against 0.47 s elsewhere. In the podcast one place holds 52 words.

**Their cause is the comparison of the sound, not the search.** In the 24 largest places of the podcast and of An
Unexpected Party the path DTW found was cheaper than the right one, by 1 to 24 %. The features say that the wrong
words sound more alike. Normalizing them does not help: subtracting the mean of each coefficient, also dividing by its
spread, and adding its change over time all made real and noisy recordings worse (An Unexpected Party 1.9, 4.8 and
7.5 % against 1.5 %).

**The transcriber catches such shifts.** Its times are coarse, but its mistakes are different. A word that starts
0.4 s before or 0.1 s after the word the transcriber heard takes the transcriber's time; the rest keep DTW's. Measured
where the truth is known, share over 0.5 s:

| Recordings | DTW | With the transcriber |
|---|---:|---:|
| Six with pauses, pace, echo and noise | 0.5 to 1.5 % | 0.2 to 0.8 % |
| 15 s of unrelated speech in front | 11.6 % | 4.8 % |
| French, German, Spanish | 2.2, 1.7, 0.5 % | 2.0, 1.7, 0.4 % |

None became worse. On this Mac it took 21 s for a chapter of 25 minutes and 53 s for one of 56. It was not tried on
an iPhone.

## Correcting the alignment with SpeechTranscriber

**Truth.** The [Buckeye Corpus](https://buckeyecorpus.osu.edu) has conversational American English with word times
corrected by hand. Its licence forbids passing it on, so neither the audio nor the text is in the repository. Two
recordings of each of 17 speakers were used, 40511 words, with the interviewer and the masked names cut out. The
corpus has no punctuation: a comma was put at silences over 0.4 s and a full stop where the interviewer spoke.
Speakers 1 to 8 served to choose the method and its margins, 9 to 17 only to check it.

**Methods**, on speakers 1 to 8 (14491 words):

| Method | > 0.2 s | > 0.5 s | Fixed | Broken |
|---|---:|---:|---:|---:|
| DTW, as in the app | 27.9 % | 15.9 % | | |
| Transcriber only | 22.6 % | 6.0 % | 2011 | 573 |
| Replace the time of a word far from where it was heard | 15.9 % | 4.6 % | 1682 | 38 |
| The same, and interpolate the unmatched words next to it | 15.2 % | 3.7 % | 1827 | 50 |
| **Corridor** | **9.0 %** | **2.1 %** | 2070 | 59 |

"Fixed" and "broken" count the words that crossed 0.5 s. The corridor runs the fine DTW again. Each word the transcriber
matched (in runs of three or more) must start between 0.1 s before the start and the end of the heard word; the words
between are limited by their neighbours. The transcriber says roughly where, DTW finds the exact place. The order of
words is kept by construction. The margins hardly matter: 0 to 0.2 s before and -0.1 to 0.1 s after give 2.0 to 2.3 %.
Longer runs and special treatment of long words did not help.

**Check with fixed margins**, share over 0.5 s:

| Recordings | Words | DTW | Corridor | Fixed | Broken |
|---|---:|---:|---:|---:|---:|
| Buckeye, speakers 9 to 17 | 25247 | 8.7 % | 1.75 % | 1863 | 112 |
| The same, interviewer left in | 25247 | 14.0 % | 2.2 % | 3098 | 107 |
| Nine of them, punctuation removed | | 16.0 % | 3.4 % | 1671 | 111 |
| Talking About Colours | 746 | 19.4 % | 2.6 % | 130 | 5 |
| An Unexpected Party | 8473 | 3.0 % | 0.9 % | 194 | 18 |
| The Letters from No One | 3737 | 0.35 % | 0.11 % | 10 | 1 |

All 18 Buckeye recordings improved, with and without the interviewer. The last three have no hand labels. They were judged by CTC alignment with
`wav2vec2-base-960h`, which shares nothing with eSpeak-NG or Apple. Against the Buckeye labels that judge is over 0.5 s
off on 0.47 % of the words, and gives nearly the same shares as the labels do (10.4 and 2.6 % against 10.5 and 2.3 %).
It replaces the transcriber as the judge of the section above, which could not judge its own correction.

**Regressions.**

- About 1.8 % of the words within 0.2 s move out of it, and 0.5 % of the words within 0.5 s.
- What is left is mostly words the transcriber missed (9.5 % of them are wrong) or misplaced. Where it heard the word
  right, 0.2 % are wrong. After silences over 1 s 21 % are still wrong, against 56 % before.
- With the margin of 0.1 s Spanish got worse over 0.2 s, 1.4 to 6.2 %: Apple's Spanish model starts words later. A
  margin of 0.2 s gives 0.9 %, and costs English next to nothing over 0.5 s (1.77 against 1.75 %).
- Clean synthetic speech, French and German do not get worse over 0.5 s.

### Without the coarse pass

The corridor comes from the heard words alone, so today's path is not needed: neither the coarse pass nor the fine
pass over 20 s on both sides. Measured on the Mac, without the synthesis:

| Chapter | Features | Coarse DTW | Fine DTW | Corridor | Transcriber |
|---|---:|---:|---:|---:|---:|
| The Letters from No One, 25 min | 6.1 s | 3.4 s | 15.3 s | 0.1 s | 20 s |
| An Unexpected Party, 56 min | 13.3 s | 7.6 s | 32.7 s | 0.2 s | 51 s |

The corridor visits 60 to 66 times fewer cells than the fine pass and needs 8 MiB of packed moves for the longer
chapter. It was timed in Python with Numba, the passes in Swift. The transcriber becomes the longest step. Run beside
the features it would make the whole about as long as today, 51 against 54 s and 20 against 25 s; the two were not
run together.

**Stretches without heard words.** The longest was 52 s in the Buckeye recordings and 8 s in the chapters. The heard
words of a stretch were removed on purpose, in six places of the two chapters; share of its words over 0.5 s:

| Silent for | DTW now | No limit | ±20 s around the line between the anchors | ±20 s around the DTW path |
|---|---:|---:|---:|---:|
| 1 min | 1.9 % | 1.9 %, 69 M cells | 1.9 % | 1.9 % |
| 3 min | 0.8 % | 0.8 %, 325 M | 0.8 % | 0.8 % |
| 5 min | 1.3 % | 1.3 %, 832 M | 1.3 % | 1.3 % |
| 10 min | 2.4 % | 3245 M, not run | 13.5 % | 2.4 %, 238 M |

Without heard words the result is that of today, not worse. The cost grows with the square of the stretch, so it needs
a limit. A straight line is not a safe one. The coarse pass is, and only inside a long stretch. The last column used
the finished path as its centre, which is a little better than a coarse path would be.

### When the text and the recording differ

Passages were removed from either side of Buckeye recordings, or one phrase was put in 12 places and removed from six
of them. Share over 0.5 s, with the margin of 0.2 s:

| Difference | DTW | Corridor |
|---|---:|---:|
| The text lacks three passages of 60 words, or one of 300 | 20.9, 34.1 % | 1.6, 1.5 % |
| The recording lacks them | 24.8, 44.0 % | 1.5, 1.6 % |
| A phrase of 4 words is not said in six of 12 places | 10.4 % | 1.9 % |
| A phrase of 12 words is not said in six of 12 places | 14.6 % | 3.2 % |
| A phrase of 4 or 12 words is not in the text in six of 12 places | 9.6, 11.9 % | 1.6, 2.0 % |

No matched word was heard more than 5 s from its true place. The worst case is a long phrase that is written again
and again and not always said: 1.1 % of the words were more than 3 s off. Words that are not said have no true time
and are not counted.

### In Swift

`SpeechAlignmentCore` takes the heard words in `AlignmentOptions.heardWords` and knows nothing of who heard them. The
results are those of the scripts: 1.72 % over 0.5 s on the 18 unseen Buckeye recordings (1.77 in Python), 2.55 % on
Talking About Colours, 0.97 % on An Unexpected Party, 0.16 % on The Letters from No One. Alignment of the 56 minutes
takes 10 s, features included, against 54 s; the transcriber needs its 51 s besides. Without heard words the output is
the same as before.

**Long silences.** When the corridor would cost more cells than today's fine pass, the coarse pass runs inside the
corridor and the fine pass follows it. Heard words were removed for 5, 10, 20 and 40 minutes: inside the stretch
1.26, 1.74, 2.66 and 3.17 % of the words are over 0.5 s off, exactly as without the transcriber.

**Few matches.** Heard words were removed at random, in six recordings; today's algorithm has 7.3 %:

| Share of the text heard | > 0.5 s |
|---|---:|
| 37 to 49 % | 5.5 % |
| 22 to 29 % | 5.8 % |
| 15 to 23 % | 8.2 % |
| 6 to 11 % | 8.0 % |
| 0 to 1 %, the words of another recording | 82.7 % |

Below 30 % the heard words are ignored. The transcriber matched 86 % and more of the real recordings on average.

**The whole way of a book**, `BookAlignment.run` with the audio converted to AAC, on the Mac:

| Chapter | Without the transcriber | With it | > 0.5 s |
|---|---:|---:|---:|
| The Letters from No One, 25 min | 28.8 s | 28.4 s | 0.35 to 0.11 % |
| An Unexpected Party, 56 min | 63.5 s | 70.4 s | 3.0 to 1.0 % |

The transcriber listens while the reference is spoken and the sound analyzed, which slows neither. `en-US` and `en-GB`
hear British chapters and American conversation equally well (at most 0.14 points apart over 0.5 s), so any English
model on the device will do.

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

The scripts of the correction are in `transcriber/`. Buckeye comes from its own site after registration.

```sh
cd experiments/alignment-languages
swift build -c release -Xswiftc -enable-testing     # dump reads the features from inside the package
python3 transcriber/buckeye.py <corpus>/s0901b runs/s0901b
.build/release/AlignmentLanguages hear en-US runs/s0901b
.build/release/AlignmentLanguages dump runs/s0901b
.build/release/AlignmentLanguages heard runs/s0901b    # the same in Swift, to hybrid.json
python3 transcriber/corridor.py runs/s0901b
```

For a recording without hand labels put `source.wav` (16 kHz, mono) and `text.txt` in the folder, and run
`transcriber/judge.py` after `dump`. The check used the recordings s0901b, s0903a, s1001b, s1003a, s1101b, s1103b,
s1201b, s1203a, s1301b, s1303a, s1401b, s1403a, s1501b, s1502b, s1601b, s1603a, s1701b and s1703a; the tables have the
margin of 0.1 s (`--early 0.1`). The scripts need Numba, and the judge PyTorch and Transformers.
