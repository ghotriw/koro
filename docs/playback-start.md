# Where the sound starts

Agreed on 29 December 2026. The rules for the start of a text's sound while its audio is loaded or is not there yet.
`tests/starts.rs` of `koro-playback` goes through the table: 4 saved states, 10 things that happen, with all words timed and with the first
half alone, in a book and in a collection, each in 8 orders of the event, `Loaded`, new audio and Play.

## The rules

The last thing the user did decides. A row says where the sound starts after it.

| What came last | With a file | While it waits for audio | Noted at once |
|---|---|---|---|
| Nothing: the saved place | Its exact seconds, else its word | Its word | |
| Nothing, and it was heard to its end | The start | The start | |
| Read to a place, or chose one | Its word. In the word where the sound is already, the sound stays | Its word | yes |
| Opened a chapter or a section from the contents | The same | Its word | with Play or the first reading |
| Tapped a word | The word, also the first one, without the pause before it | The word | yes |
| Moved the slider, or skipped | Those seconds | The place in the text | yes |
| Next, or the chapter before ended | The start of a chapter; in a collection the saved place | The same | yes |
| Other audio came | The same word in it | The same | |
| Nothing after it could be played | Its end, and it stays finished | | |

After Play the sound leads, and reading in its text moves nothing. While Play waits for audio nothing sounds, so reading still counts.

"The start" of a chapter is the start of its audio. A place that lies after the last word with a time is "in the rest".

## Where the machine was not of one mind

The table found these; all are as proposed now.

| | Case | Before | Now |
|---|---|---|---|
| 1 | Heard to its end, words for a part of the text only, Play in the reader | Play before `Loaded`: the start. After it, which is usual: the last word with a time | The start |
| 2 | Heard to its end, a skip before `Loaded` | Counted from the end (80 s of 100 after 20 s back). After `Loaded` from the start | From the start |
| 3 | Reading in the rest while the sound is in the rest too | The sound stayed, but the next launch started at the last word with a time: everything heard after it was lost | The next launch starts where the sound was. The library has both: `Progress::Listened` can name the place in the text too |
| 4 | A place from another device | With a file: taken before Play, not after it. While it waited for audio, with only a reader open: not taken before Play, and taken after it | Taken before Play and not after it. It moves an open text without sound too |

Of the same kind, found on the way: the audio began at its very end, and so was over at once, when Play was pressed in the reader of
an entry heard to its end while the player had another one (with words for a part of the text), and when the end came from another
device while the player was paused in the entry. Both start over now.

Two things follow from 4. A pause while the audio is still awaited takes the place that came meanwhile: nothing was heard here. And an open
text whose slider the user has moved stays, since nobody else knows of that.
So does one that a link was followed from: the way back leads to the place before the link, and Play begins there.

In the rest, the text and the sound move apart from each other. While the sound is paused there, the place of the text is the one the
library has, and it moves the text also when the seconds stay.

## In the code

`Start` in `machine.rs` is what decided, as long as something is still to come of it: the audio, or how long it is. It replaces five fields
of `Held` that could contradict each other. `is_opened` stays apart: it says that the place is not noted yet, whatever the start is.
