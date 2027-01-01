# Phase 3: listening

**Agreed before code** (27 December 2026). The behaviour is that of koro-swift: `PlaybackSession`,
`PlayDecision`, `NextEntry`, `NextChapterPreparation`, `PlaybackFollowing`, `LiveSpeech`, and their 284 tests. This page
says who does what here.

**State** (28 December 2026): 3a and 3b are done, on both systems: files and speech play, and the text goes along. Both were
tried by hand on the iPhone 14 Pro and the Redmi 10C, and speech is measured there (see "Measured"). **3c has begun:**
its details are under "Away from the screen", and steps 1 to 3 of its order are done and tried by hand with speech on the
iPhone 14 Pro and the Redmi 10C. Half an hour on the locked Redmi went well (step 5); longer listening without a cable stays open
until the release. Until then the model is placed by hand (20 under "Speech").

Left over from 3a and 3b:

- The memory with the reader open is not measured, and headphones that change while speech sounds were not tried.
- Android: when the last chapter is very short, its last line can be under the player bar until the user scrolls.
- The way back after a link is kept by both apps. It could move into the core.
- **Speech behind the locked screen without the Neural Engine.** iOS 27 keeps it from apps in the background that lack the capability
  [Background Inference](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.background-tasks.continued-processing.inference).
  That page names no devices; the [release notes](https://developer.apple.com/documentation/ios-ipados-release-notes/ios-ipados-27-release-notes)
  (174796039) speak of those with Apple Intelligence. The iPhone 14 Pro speaks without it. By the list in Xcode 27.3 only teams of the paid
  programs can have it. The way out is the CPU: Phonon takes `PTTS_UNIT_CPU` with the same model. On the Mac (M2 Pro) it makes 30
  times real time and the Neural Engine 38, with the same memory and twice the CPU time: 12.5 s for 152 s of speech.
  iOS watches the CPU of apps in the background too: an [old guide](https://developer.apple.com/library/archive/documentation/Performance/Conceptual/EnergyGuide-iOS/WorkLessInTheBackground.html)
  has the example of 80 % over 60 s. The worst case is a first filling at 2 times speed, 4 minutes of speech at once: about 20 s of CPU time on
  the Mac. **Measured on the iPhone 14 Pro** (29 December
  2026, a book, the screen locked, no cable, 21 minutes at 1 and 1.75 times speed, the most the player offers): the CPU makes speech at 23 times
  real time, with 5.6 s of CPU time for a minute of speech. With the playback the app takes 9 s of CPU time a minute at 1 and 12 to 14 s at
  1.75. The busiest minute, a filling of 215 s of speech at once, took 45 % of one core. The model was loaded in 2.3 s, the first sound came
  0.06 s after the engine began. The system called the phone's warmth normal all the time and never stopped the app. The battery went from 50
  to 45 %, told in steps of five, so that says little. The same book with
  `PTTS_UNIT_ANE`, which is Core ML's "CPU and Neural Engine", at 1 time speed: 2.9 s of CPU time for a minute of speech with the screen on, and
  2.7 s behind the locked screen (6 fillings, 7 minutes of speech). So this phone uses the Neural Engine in the background too, and it halves
  the CPU time of speech; the speed is the same, 25 times real time. Its first loading after an installation took 10 s. While the text
  follows the sound on the screen the app takes 11 s of CPU time a minute beside the speech, more than speech on either.
  How Core ML behaves where iOS refuses the Neural Engine is not known: it can go over to the CPU by itself, or fail.
  **So the Neural Engine stays, and where it fails the CPU takes over**: `SpeechEngine` loads the same model anew, goes on from the last whole
  group, and stays on the CPU until the app starts again. A refill has more than a minute for that. Tried with a fake engine only.
- Before the release: a full review of the merge and of the machine, and the checks by hand of `phase-2.md`.

## Who does what

| Part | Does | Knows nothing of |
|---|---|---|
| `koro-playback`, a state machine | Takes one event and the time, gives commands and what to show. No threads, no files | SQLite, players, screens |
| `KoroPlayer` in `koro-ffi`, one for a library | Reads what the machine asks of the library, and writes what it wants saved | Players, screens |
| The app | Plays files and sound, holds the audio session, shows, and talks to the lock screen | Which entry is next, where it starts, what is saved |

The app makes two calls, both away from the main thread:

- **`handle(event) -> Answer`**, one after another, on a queue of its own. It reads and never writes, so a long import
  does not hold up Play. The answer has the commands in their order, what to show if that changed, and whether there is
  something to store.
- **`store()`**, on the queue where the app makes its changes to the library, whenever an answer says so. It gives nothing
  to show but the reason of a failure: of answers from two queues an old one could be shown last.

The core starts no thread and calls nothing back. That is the boundary the apps have now. `KoroPlayer` holds no lock while
it writes.

Its types are those of the machine, many with another name (`PlayerButton`, `PlayerState`, `TextPlace`): SwiftUI, Compose
and Media3 have a `Button`, a `State` and a `Player` too.

## How long a command lives

Every command has a number, higher than those before it. A report carries the number of the command it is about, taken **when
the report is made** and not when it is handled.

- **What sounds** belongs to the last `Load` or `Speak`. A new one, or `Unload`, ends the one before with all it had
  begun: loading, seeking, speech that is being made. The app drops its player and its observers; a call that makes speech
  is told to stop at the next block, and the next one waits for the engine. Whatever still comes of it has an old number
  and changes nothing.
- **A seek** is open from the command until `Sought` with its number, from the completion of the system's player. While
  one is open no `Time` counts: the player can still tell a time from before the seek, and it would carry a number that
  is right. A seek that another one replaced is never confirmed. Nor does `Ended`: one that was sent just before the
  user went back would start the next chapter. Only after a seek to the end, of sound that plays, it counts at once: a
  player tells the end one time, and which of the two comes first is its affair. `AVPlayer` told `Sought` first, and
  `Ended` 40 to 250 ms later, also when it stood at the end already (measured on the Mac). With Media3 the app tells both, in this order.
  `Load` has its start inside, so its first times come after `Loaded`. If a confirmation is missing for 2 s, the next
  `Time` or `Ended` counts again, or the place would stand still for good.
- **`Seek` says whether the sound goes on.** After its end `AVPlayer` stands still, and a seek alone does not start it.
- **`Time` never goes back** without a seek: a report can be late, and its number is right. Only after a seek whose end was
  not told every time counts, or a wrong one would stand for good.
- **`Time` counts only while the sound is started.** Stopped sound is where it was sought, whatever the player rounds it
  to.
- **An activation** has a number too. `ActivationFailed` of an earlier one stops nothing.
- **What was prepared** lives until `DropPrepared`, or until a `Load` names its number and takes it over. Its
  failure is only noted: the chapter is then loaded as usual.
- **A read of the library that fails** during `handle` stops the sound and is shown as the reason. The entry stays the one
  that played last, and no note is lost, since it may still be there.
- **`Stop` ends no load.** Paused sound goes on loading, and paused speech keeps what it has and makes no more. `Next`,
  `Previous` and `Close` give `Load` or `Unload`, which end it.

## Events

| From | Event |
|---|---|
| The user, with the place of the button: a reader and its ID, the mini player, or the system | `Play`, `Pause`, `Seek` (the entry its bar showed, and seconds or a place in the text), `Skip(seconds)`, `Next`, `Previous`, `Confirm`, `Decline`, `Close`, `SetRate(rate)` |
| A reader, with its ID | `ReaderOpened(book, place, is chosen)`, `ReaderClosed`, `ReaderShown`, `ReadTo(place)` once the text is still, `PlaceChosen(place)`, `WordTapped(place)`, `ChapterOpened(place)` with the section it leads to, `LinkFollowed`, `WentBack(place)`, `ReturnedToLink(place)` |
| The sound, with a number | `Loaded(duration)`, `Failed` before or after `Loaded`, `Sought`, `Time(seconds)` about 20 times a second, `RanDry`, `Ended`, `Made`, `MakeFailed`, `Prepared`, `PrepareFailed` |
| The system | `Activated`, `ActivationFailed`, `InterruptionBegan`, `InterruptionEnded(resumes)`, `OutputLost`, `WentToBackground`, `CameToFront` |
| The library | `LibraryChanged(changes)` |
| The app | `Launched`, `Quitting`, `VoiceChosen(voice)`, `EnginesChanged(engines)` |

**Where a button is decides what it does.** Play in a free reader starts at the place it shows, and in the mini player
goes on with the sound. Next in a book asks first on a screen, in the window it was pressed in, and never from the system.

**A seek names its entry,** since its seconds mean something only there. What the user had just read, or the end of a chapter,
can come first and take the bar to another one: then nothing moves.

Every reader that has a place it has not told of yet tells it before the event of any button, also one of the mini player
or the system, and before `WentToBackground` and `Quitting`. So the core has no timer for a text that is being scrolled.
Sound that breaks off after it began, as a file that is damaged further on, is `Failed` and stops at the last place heard.

## Commands

| Command | |
|---|---|
| `Load(n, file, start, rate, plays, prepared)` | |
| `Speak(n, rate, plays)`, `Make(m)` | See "Speech" |
| `Start(n)`, `Stop(n)`, `Seek(n, seconds, plays)`, `SetRate(n, rate)`, `Unload(n)` | |
| `Prepare(n, file)`, `DropPrepared(n)` | The next chapter, 30 s of listening before the end. Speech is prepared by a `Make` |
| `Activate(n)`, `Deactivate(n)` | The audio session of iOS, the audio focus of Android. The Mac answers `Activated` at once |

**What to show** is one value: the entry and its book, idle, preparing, playing, paused, waiting (and for what), finished
or failed (and why); whether it is only previewed, which shows no mini player; whether the lock
screen has it; seconds, length, share and rate; the range
of the spoken word with the identity of the text it is in; whether Next, Previous and seeking are possible; a question
that is open; an entry that was passed over; and for each reader whether it follows, which chapter its player bar
controls, with the seconds, length and share of that chapter, what its buttons can do, and where its text has to go. The mini
player, the readers and the lock screen all show this value and work out nothing.

**Where a text goes** is said in two ways. `along` is where it goes with the sound: the spoken word, the last one in a silence,
the place where a chapter waits for its audio, or the start of a chapter that has just begun. The app scrolls there, softly and
not while the user has a hand on the text. `go` has a number and is a jump, once: the paused sound was moved, or the user moved
the slider of a text without audio. That slider names a place and the text it is in, as it is on the screen, and the core takes it for one
the user chose. After an edit the library carries it over, as any other place.

## Places: noted at once, stored later

What the user did is **noted** in the memory of the library as soon as its event is handled, and **stored** by `store()`.

- **A note has the date of the event,** later than all that was known of the entry then, and later than the note before
  it. For each entry the last place read and the last seconds heard are kept, with the end of the chapter if it was
  reached; for each book its place, and for each folder what was last used.
- **Reading sees notes.** `open_book`, `open_entry`, `book` and the start of playback take the later one of the noted and
  the stored place. So a book that is closed and opened again is where it was, also when the place could not be stored.
- **The order of opening:** a reader opens after all events and all changes that were asked for before. The app lets both
  queues run up to there first, as it does with the one queue now.
- **Every change of the library stores the notes first, in the same transaction.** `store()` is a change that does nothing
  else. So new audio, an edit, a deletion and a merge always find the last place, while the seconds, the timings and the
  text still belong together, as koro-swift saved the place before audio was replaced. If the change fails, the notes
  stay.
- **Notes are stored with their own dates.** `save_reading_place` and `save_listened` date a place when it is written, so
  this is new. **Everywhere the later one holds:** when a place is read, stored or merged. A note that is stored late
  never covers a newer place from another device. A note made in another text is carried over the known edit, or dropped.
  One that comes from a text nobody knows is refused; koro-swift dated the stored place anew instead.
  One of an entry that is gone is dropped.
- **A note goes only if it is still the same one.** A change takes the notes as they are, writes them, and after its
  commit forgets those that no later one has replaced meanwhile. A place 200 noted while 100 is written stays.
- **When storing fails** the notes stay, and `store()` says why, once for a row of failures. Every event but `Time` is an occasion to try again,
  and so are the 15 s of playing. Until then only the end of the process loses them.
- **The app waits for the last `store()`,** with the time the system gives: a background task on iOS, up to 5 s before the
  Mac quits, and on Android in the scope of the process, not in that of a screen.
- **The lists of folders** are read again at every saved place today, which phase 2 left for here. The store notes apart
  when only the place, the activity or the last entry of a folder is another, and a list is then read again only while it
  is on the screen.

In `koro-library` this is `note`, `store` and `has_notes`. A read gets the records with the notes in them, by the same
code that stores them, so what is shown is what will be stored. Of a note and a stored place with one date the stored one
holds: other devices may have it already. A manifest has only what is stored, so `store()` comes before it.

The readers save nothing themselves, and `save_reading_place` and `set_last_entry` are gone from the interface.

## Several readers

There is one sound and any number of readers: windows on the Mac, a chapter outside the flow over its book. Each has an ID
that the app gives it, and names it in its events.

- **In the core, for each reader:** the entry or book it shows, its last place, and whether it **follows** the sound, by
  the rules of `PlaybackFollowing`. It opens following while its book plays, or when it opens at the very place of the
  paused sound. It follows after Play, a tapped word, Next, Previous, a skip or a seek. It is free once the user, while
  the sound is paused, reads on or chooses a place. Two readers of one book can differ.
- **A link is no reading,** also while something plays (decided 27 December 2026; in koro-swift links did nothing). A
  reader that followed a link is **away**. Its text stays, also while the sound plays on, nothing is noted, and its bar
  still controls the sound, so that Pause is at hand and Play goes on where it was. `WentBack` returns to the original
  place and clears `is_away`. A tapped word clears it too and plays there. Once the user reads on while the sound is
  paused, the reader is free as after any other reading, and Play starts at the place it shows.
  Dismissing the way back leaves the player's place alone. If the user follows a link from A to B, dismisses the way
  back and follows another link to C, the way back now leads to B. The reader sends `ReturnedToLink(B)`. The core
  decides in the order of events, since the reader may still be waiting for the answer to `ReadTo`. While the sound
  plays, it goes on and the reader stays away. Otherwise, if the reader is still away, Play starts at B without
  changing the saved place at A. If the user has read on at C, the return saves B as a chosen place.
- **Why there and not in the reader:** following decides what the buttons do. Play in a reader that follows goes on at the
  exact second, and in a free one starts at the place it shows; its bar controls the chapter that sounds, or the one that
  is read. In the apps this would be two copies of a rule of playback.
- **In the app:** the scrolling itself, the text and its geometry, and when a text is still. It moves the text only where
  the shown value says for its ID.
- The sound outlives its readers. An entry that was only previewed goes with the last reader that shows it, as in
  koro-swift.

- **A reader opens at a chosen place or where the user was.** Opened from the contents or a note while its book plays it is
  free, and its bar is that of the chapter it shows. Scrolling while the book plays changes nothing, so it stays free; in
  koro-swift the scroll made it follow.
- **A button outside the readers** takes along every reader that shows what sounds; one in a reader takes only that one.
  Next and Previous end a link as a tapped word does: the user chose another chapter.
- **A reader without the sound** has seconds of its own, which its bar moves and Play takes. They end with the last word,
  since nobody knows how long audio is that was never loaded. In other audio they are at the same word.

## What the machine does otherwise than koro-swift

- An unreadable library is shown as the reason, with the entry; koro-swift emptied the player.
- A chapter opened from the contents is noted whole with the first reading or Play. In koro-swift the book went there and
  the chapter kept its old seconds, where the next launch then started.
- Audio that is replaced while it plays goes on at the word heard last, not at the one of the last note, up to 15 s old.
  When the library has the new audio and the player was not told yet, what is noted is the place in the text.
- Reading on in a part of the text without word times is noted where the user reads. koro-swift went back to the last word
  that has one.
- While a chapter waits for its audio, reading is reading, also after Play: nothing sounds that would lead. The audio
  starts where the user has read to in the chapter; in another one the player waits on, the reader is free, and the
  book comes back once the audio plays. In koro-swift such reading was not saved.
- What was heard before a read of the library failed is noted as soon as it can be read again.
- A chapter that was only opened is not what the next launch brings back. In koro-swift it was.
- The end of audio that was replaced meanwhile finishes nothing: the new audio goes on at the last word that was heard.
- After the end, a place in the last word is a place to play from. In koro-swift Play then started over.
- What an edit does to a place that waits for audio is the library's work alone: Play notes the place, and the audio starts
  where the library says.

## Apple

- `SoundOutput.swift` carries the commands out with one `AVPlayer` for each file and knows no rule. `Loaded` is told once
  the file is at its start, and a seek before that is where it starts. Files are opened with exact times: without them a
  place in an MP3 of variable bit rate can be beside its word. `FileSoundTests` play real, silent files.
- `LoadedSpeech.swift` is the same for speech, on `AVAudioEngine`. Twenty times a second it asks what is heard, tells it, and hands
  over what is missing to two seconds. Without a sound to hand over it tells `RanDry` once, also when Play finds nothing after a
  pause. When the output changes the system stops the engine, and it goes on from what was heard last. If the system lets nothing
  sound for 2 s, that is `Failed`: a call takes the sound a moment before the app is told. `SpeechMaker` has the thread for
  `make`, and asks to free the model.
- "Preparing speech…" is shown above the bar, and only when it takes longer than 0.4 s: on the Mac a jump is made
  sooner, and it would only flash.
- `PlayerModel` has the queue of the events and keeps what is shown in parts, so that a view hears only of its own: the time
  comes 20 times a second. Only the slider reads it, and the menu of the speed is made anew only for another speed: iOS closes
  an open menu whose view is made again, and no speed could be chosen while it played. Each open text has a `ReaderPlayback`, which closes the reader in the core when it goes.
- A place that was scrolled to is told once the text is still, or before a button and before the app leaves.
- The text goes along with the word at the reading line, and waits for 3 s after the user has touched it or while some of it
  is selected, as in koro-swift. The word has only a background; koro-swift changed its colour too, by a setting.
- The library is opened by the app. Quitting the Mac app waits for the last `store()`, up to 5 s; on iOS a background task
  does. A list of folders is read again for places alone only while it is on the screen.
- iOS may play in the background already (`UIBackgroundModes`), but it does not hear of interruptions and pulled out
  headphones before 3c.
- With `-mutesSound YES` nothing is heard.

## Android

- `SoundOutput.kt` carries the commands out with one `ExoPlayer` for each file or `Speak`, on the main thread. A seek is done when the
  player is ready again, which it is not before all seeks that were asked for. Paused sound that is brought to its end tells
  `Ended` only when it should play, as `AVPlayer` does. `FileSoundTest` plays real, silent files on a device.
- **Speech is a source of its own for that player** (`SpeechSource` in `Speech.kt`). Media3 asks it for the next tenth of a
  second when the system takes it, and it asks `take`, so nothing is loaded and no thread waits. It begins where the core says the user is.
  On a pause the player is stopped, not only paused: it keeps its place and drops the sound, as on Apple.
  `SpeechSoundTest` has the tests of `SpeechSoundTests`.
- **Speech begins with the first sound there is** (`EarlySound`). By itself Android waits until the buffer of its `AudioTrack` is
  full, which is up to half a second of sound that has to be made first.
- **When it has run dry the app finds out itself.** Android keeps the last moments until more comes (up to 90 ms in the emulator),
  so Media3 takes itself for ready, and after ten seconds for stuck. The app looks whether the core has nothing more and the
  clock is at the end or stands. It goes on from what was heard, so that nothing of a word is lost.
- **After `RanDry` nothing is taken before the core knows of it,** on both systems (`settle` of `SoundOutput`). Reports go
  through the queue of the events, and until this one is through, `take` would still give every moment that is made.
- `MODELS=FOLDER scripts/test-android.sh emulator`, with Phonon in `FOLDER/phonon`, also lets it speak a text in the reader
  (`SpokenTest`). An emulator with one core needs many seconds for a jump: start it with `-cores 4`.
- **An MP3 is read by `ExactMp3.kt`,** which counts its frames before it plays. Media3 finds a place by the table of a hundred
  entries in the file, or takes the bit rate for constant: in an hour of speech with a variable bit rate that is 3 s beside
  the word in the median and up to 12. Its own exact way (`FLAG_ENABLE_INDEX_SEEKING`) is left out as soon as there is such a
  table, or the bit rate only looks constant.
- `PlayerModel` is there from the start of the process, and its events wait until the library is open. An event is handled
  once the answer to the one before is taken, on the main thread.
- A text under another screen is not kept, but its `ReaderPlayback` is: for the core it stays open until the user goes back
  from it, as on Apple. After the end of the activity or the process it opens anew where it was. One that followed the sound opens at
  the place of the sound, and not at its line, or the core would take it for a chosen place. If it was where a link led, the core first gets the place from before it and then the link, so it is still no reading.
- **The reading line is a third down the screen,** as on Apple; in phase 2 it was the top line. The text goes along with the word
  there, a place opens there, and it is what counts as read, so what was just heard stays in sight. It is a share of the window
  and not of the list, which gets smaller when the player bar comes: that would have been a reading. At the start and the end
  of a text, which do not come to the line, the place is the one that was shown last. In a window so short
  that a third would be under the bars it is the middle of the list. Another size brings the same words back, also those that
  were scrolled to just now. So does a picture that gets its height once it is read.
  It waits for 3 s after a touch, as on Apple.
- The app stores in `onStop`, in the scope of the process.
- Without a service the system can stop the sound any time once the app is not on the screen, and another app that takes the
  audio focus is not heard of. Both come with 3c.

## Speech

**Agreed before code** (28 December 2026). The behaviour is that of `LiveSpeech`, `SpeechBuffer` and
`books-live-speech.md` in koro-swift, also where speech begins and what a pause does.

### What decides the rest

Phonon speaks in groups of sentences, of up to 50 tokens. In a novel that is 1.4 to 20.5 s of sound, half of them under 6 s. The sound comes at once, but
**the times of the words and the place to go on from come only when the group is whole.** An iPhone makes a group in less
than a second (26 times real time), the Redmi in an estimated 1 to 9 s (2.2 times).

### The parts

| Part | Does |
|---|---|
| `koro-speech` | A trait, `Speaker`: `speak(text, voice, speed)`, which gives sound and groups. The list of the voices comes with phase 4, where it is first shown. Phonon is the first, a fake in the tests the second. Speed 1 is the engine's own; the steps of `PhononSpeed` make its `duration_delta` |
| `koro-playback`, the buffer | The sound and the words of one `Speak`, on one line of time from its start. No threads and no engine |
| `koro-playback`, the machine | When to speak, from where, when to make more, what is noted. It shares the buffers with the two threads of the app: `Speeches` says which `Spoken` a number is for |
| `KoroPlayer` | Holds the engine and the buffers. The buffers have a lock of their own, held only to copy, so the sound never waits for a read of the library |
| The app | One thread for `make`, and a player that takes the sound |

Three calls are new:

- **`make(m)`**, for the command `Make` m, blocks its thread. It reads the text and speaks into the buffer of its `Speak` until
  enough is there, the text is over or m has ended. The first one loads the model. After an error the engine is dropped, so the
  next call begins with a new one.
- **`take(n, from, count)`** never blocks. It gives samples, or says "not yet" or "the end", which is also said of an n that has
  ended. Without `from` it begins where the user is: that is the first call after `Speak(n)` and after a `Seek`. The next ones go
  on where the last one ended.
- **`unload_model()`** frees the memory (22).

The sound does not go through the event queue, and no text or voice crosses the boundary: the core knows what n speaks.

### Making, stopping and going on

1. **`make` runs on a thread of its own in the app,** one call after another: a serial `DispatchQueue` on Apple, not the pool of
   Swift's tasks, and one thread on Android. The core still starts none.
2. **The machine asks for sound by a command, `Make(m)`.** The core knows which text m is for, that of the `Speak` or of the next chapter.
   It comes after a `Speak`, and again when 1 minute or less is left at the rate that is heard. The app calls `make(m)` and reports
   `Made(m)` or `MakeFailed(m)` when it returns. One `Make` lives at a time.
3. **Nobody tells `make` to stop.** After each block it looks whether m still lives. If a pause, a new `Speak` or `Load`, or
   `Unload` has ended it, it returns at once and the next `make` begins. Enough sound ends it at the end of a group.
4. **A pause keeps the whole groups and drops the one that is not whole,** at once, as in koro-swift. What the stopped call still
   gives counts no more, and Play asks for a new `Make` from the last end of a group. If that group was heard in part already,
   the place stays, and the sound goes on from there once it is made again.
5. **More than 2 minutes without the end of a group** is a failure, as in koro-swift, so that the memory has a limit.

### Where it starts

6. **Speech is made from the start of the sentence and played from the chosen word,** as in koro-swift, so that the sentence keeps its
   melody. The time of the word is known once its group is whole; until then nothing sounds and "Preparing speech…" is
   shown. On the Redmi that is some seconds. A word without a time is played from the one before it that has
   one, else from the start of its group. (Beginning at the word
   itself would sound sooner. Decided against on 28 December 2026: the melody matters more.) A refill goes on from the
   end of the last group, also inside a sentence.
7. **Until then the place is the chosen word,** which is also the one shown. From the start of a chapter the sound begins at
   once, and its first words are shown when their group is whole.
8. **A jump inside the buffer** is `Seek(n, seconds)`, as in a file. **Outside it** is a new `Speak`; paused, nothing is
   made before Play. A skip beyond the buffer estimates the place in the text by the words so far, first by 15 UTF-16
   units a second, as in koro-swift.

### What was heard

9. **The app reports `Time(seconds)`** from the clock of the system's player, as with a file: what it has played, not what it
   has taken. Only this moves the place, trims what is more than 30 s back and says how much is left.
10. **`Loaded` is told with the first sound, without a length.** If the sound runs out, the app tells `RanDry(n)`, which is
    new. "Preparing" is shown until the next `Time`. `take` then gives nothing before 3 s are there or the text is over, or
    a slow phone would stutter word by word.
11. **`Ended` is told** when all was played and `take` said "the end". The place is then the end of the text.
12. **A place in the text is noted, never seconds.** Speech has no `audio_hash`, and with none `save()` notes nothing today. It
    notes `Read` at the same moments as for a file: every 15 s, on a pause, a jump, the background and the end. The place is that
    of the last word that has begun, or the start of its group while that has no words.

### What is spoken, and by which voice

13. **Spoken is** a text without a file here whose source is speech: in a book also when the audio is lost or on
    another device; outside a book only when there is none, else it is missing, as in koro-swift. Audio that the user removed is none (phase 4). A file that is here
    always wins. A collection that plays on still passes over entries without audio.
14. **`Track` has the voice and speed of the book.** Without one it is that of the app, which the app tells
    at launch and on a change (`VoiceChosen`). It starts as `phonon:Teddy` at speed 1, as in koro-swift. The screens to choose a voice
    come with phase 4.
15. **Another voice, speed or text** begins a new `Speak` at the word that is heard; on a pause with the next Play. After an edit the
    library says where the word went, as for any place; koro-swift carried the whole word. If there is no model for the new voice, it
    waits for one. So does speech whose model goes, though some of its sound can be there still.
16. **The bar is by the text,** without a length, as it is now for a text without audio.

17. **Paused without sound** is an ordinary state: the player stands in the text, a jump or a skip moves it there, and Play speaks
    from there. So a jump on a pause makes nothing.
18. **The end of a text is saved as its last character,** as after a file. Play from a place saved there begins again, or only the last word would be
    heard after the next launch.

### The next chapter

19. **It is prepared once this one is made to its end** and 30 s of listening are left. Before that nobody knows how long it
    is, and the engine is busy. For speech the app has nothing to prepare, so there is only a `Make`, and the `Speak` that comes
    later has the sound already. A file after speech, and speech after a file, go the same way.

### The model

20. **Until phase 4 the model is placed by hand,** in `Models/phonon` beside the folder of the library, never in it. On the Redmi
    that is the folder for files of the app that `adb` can write to. The app gives `KoroPlayer` the path of `Models`, and it looks there
    once for the engines it knows. A model that comes later is told by `EnginesChanged`.
    Without a model the state is `Waiting(Model)`, which is new, and nothing is downloaded. A chapter that is only a picture waits for
    none: `Waiting(NoText)`.
21. **The first loading takes about 10 s on an iPhone,** later ones 1 s. "Preparing speech…" is shown meanwhile. Loading before Play
    waits for the measurements: it costs memory in every open book.
22. **The model is dropped a minute after the last use,** as in koro-swift. The app has the clock and asks a minute after each
    `make`. The core refuses while speech plays or is wanted, or the engine still works, and the app asks again a minute later.

### The sound on both systems

23. **Apple:** `AVAudioEngine` with a player node and the time-domain unit for the rate, as `SpeechPlayer` in koro-swift, with 2 s
    handed over ahead. A change of the output stops the engine, and it goes on from the last place heard.
24. **Android: the `ExoPlayer` that files have,** with a source of its own that reads `take`. Rate, focus, the end and the time
    that was really heard are the code of 3a. In the emulator the first sound comes 0.2 s after the `Speak` when it is made
    already. On the Redmi it comes 0.11 s after that of a bare `AudioTrack` (169 and 58 ms, medians of 15). The limit agreed was
    0.2 s, so it stays.

### The jump on the Redmi

A jump to a chosen word waits for its group. That is the time until the engine returns (0.74 s, since it finishes the frames it
has begun), the planning of the text (0.3 s more for a long chapter than for a short one), and the group itself, an estimated 1 to 9 s. It
is measured once it works. What can make it shorter without a change of the melody: `make` gives the engine only the next
paragraphs, since it plans all it gets before the first sound; and the fork stops sooner. Neither is done before the Redmi is
measured.

### How texts and words are cut

- **A sentence** ends where Unicode says (UAX 29), and with its paragraph, but not after a title or an initial: `Mr. Smith`, `J. R. R.
  Tolkien`. Against `NLTokenizer` on six books: 25,711 starts are the same, 1 is only here, and 37 only there, most of them after
  initials and `St.`, where it cuts a name in two.
- **The words of a group** are found in its text as in koro-swift: without the marks around them, and those that Phonon told no time for
  share the gap by their length. Phonon gives the words as they are in the text, so unlike there no other spelling is looked for.
- **Early words** (29 December 2026, with xn-ptts `v0.10.2-koro.1`). The engine tells of a word 0.5 s after it was made in the median, at most
  1.4 s, and not only when its group is whole. Without them a sentence of 21 s had no highlight on the Redmi for its first ten
  seconds. The buffer keeps them apart: they show the word that is heard and give the saved place, also in a pause inside the group. A
  chosen word is still reached by the last times alone, which take the place of the early ones when the group is whole. In 8 minutes with Core ML
  1,543 of 1,609 words came early, all at the same place in the text, and 99 of 100 within 5 ms of their last time. The Redmi is as fast as
  before (2.68 and 2.63 times real time). The jobs that make files pass over them.
- Inside a text Phonon passes over marks with nothing to say, such as `* * *`. A text of them alone is an error of the engine, which is
  a matter of xn-ptts and not of this repository.
- With Phonon on the Mac, 6 calls one after the other gave all words of 7 minutes once and in their order, begun in the middle of a
  chapter and at its start.

### Order

All five steps are done. `scripts/probe/run-android.sh` and `scripts/probe/run-apple.sh` run the test apps, which tell the numbers of step 5 but
for those that need a sound.

1. The trait, the buffer and its tests (`SpeechBufferTests`, `SpeechStreamTests`).
2. The machine, with `BookSpeechPlaybackTests` and `EntrySpeechTests`, and speech in the random histories: `Made` late, sound that runs
   dry, a file or another text that comes meanwhile.
3. `KoroPlayer`; the type `Phonon` goes, and the two test apps move to the new calls.
4. Apple, then Android.
5. On the iPhone and the Redmi: the jump, the first sound, memory with the reader open, and 2 times speed, which the Redmi may not keep up.

Not ported, since there are no jobs before phase 4: the tests about the queue, priorities and downloads.

## Away from the screen

**Agreed before code** (28 December 2026). The behaviour is that of `PlaybackAudioSession`, `NowPlayingPublisher`,
`ReaderNowPlaying` and `AudioSessionController` in koro-swift. Android has no model there: it does the same by its own means.

### What the system shows

1. **It shows what plays from the first Play on,** until the player is closed or fails, also paused, waiting and finished. An entry
   that was only opened, or brought back after a launch, is not there before its first Play. The core says so in a new field of
   `Shown`, `is_offered`, so that both apps have one rule.
2. **Title, folder, cover:** the title of the entry, the name of its folder ("Koro" without one) and the cover of the library, or the one
   drawn from the title. `Shown` names the folder; its name and cover are in `LibraryModel.folders`, which is read again after each
   change of a folder, also when no list is on the screen. So what the system shows is made anew when either of the two changes. While
   speech is prepared or the entry waits, the reason comes before the name: "Preparing speech… · Emma". The clock then stands, or the
   system would let the time run on. On Apple what is prepared is `buffering`, not `paused`, so that the button can be Pause and not a
   Play that does nothing.
3. **The time** is told when something happens and not 20 times a second: the system counts on by itself. It is told again when it is more
   than 0.5 s beside, as after a stall. Speech has no length and no slider there, as in the bar. On iOS the app takes the lock screen
   back when it comes to the front, if it plays and another app got it meanwhile: from the background the system ignores that.
4. **Buttons:** Play, Pause, 10 s back and forward, Next, Previous, and the slider for a file. They are events from `System`, so Next in a
   book does not ask. What cannot be done is disabled.
5. **The two buttons beside Play should be the skips, on both systems:** a wrong touch on Next loses the place in a book. iOS showed those
   when it was offered both. On Android the app asks for it, with Next and Previous outside them. Two and three presses on headphones
   should be Next and Previous. The system and the headphones have the last word, so both are looked at on the phones.

### Interruptions and outputs

6. **A call, an alarm, Siri or another app** is `InterruptionBegan`. The core has the rest and its tests: it pauses, and
   goes on only when the system says so, the sound was wanted before (also while it was still prepared), and the user did nothing
   meanwhile.
7. **Android says it by the audio focus.** Lost for a while is `InterruptionBegan`, back is `InterruptionEnded(true)`. Lost for good is
   `InterruptionBegan` and at once `InterruptionEnded(false)`: another player took over. Where others would only be quieter, as for a
   voice that gives directions, speech pauses. A focus that comes back when nobody wants it any more is let go, and so is that of an
   entry that finished with nothing after it. On iOS the session stays then, as in koro-swift: letting it go could start the music of
   another app. Every Play asks anew.
8. **Pulled out headphones** are `OutputLost`: a pause that nothing ends but the user. On iOS the reason of the route change says it, on
   Android `ACTION_AUDIO_BECOMING_NOISY`. Headphones that are put in change nothing.
9. **After `OutputLost` nothing goes on by itself.** iOS interrupts the session of the app that is Now Playing when its output goes, and
   `AVPlayer` pauses. `AVAudioEngine` stops at any change of the output, also when headphones are put in, and there our app starts it
   again by itself, as it has to. So the app stops the sound the moment it is told of a lost output or an interruption, and
   does not wait for the core to say so. That it does not do so after a lost output is tried on the iPhone, with a file and with speech.
10. **A sound that is stopped while its session is activated** is started again once that is done, as in koro-swift: letting go of the
    session a moment before can stop it. Our app does not do that yet. Only the last `Activate` counts, and only if the sound
    should still play: a late answer never undoes a Pause.
11. **Android asks for the focus before anything sounds,** and since Android 15 it gives the focus only to an app that is in front or has a
    service in the foreground. So the order is: the service, unless the app is in front; then the focus; then the sound. That matters for
    Play on the lock screen after a long pause. The core can say `Activate` after the `Load` of the same answer, when a reader starts
    another chapter. So the app holds every new sound back until the focus is there, and after a refusal until the next `Activate`. On iOS
    the sound still does not wait (4 under "Settled here").

On iOS the app uses what koro-swift does: `MediaSession` of the framework NowPlaying, the messages `didBecomeInactive` with
`systemInterruption` and `resumptionRecommendation` of the audio session, and for a lost output the reason `oldDeviceUnavailable` of the
route change. An interruption with the reason `routeDisconnected` is `OutputLost` too, and no `InterruptionBegan`. The older
`MPNowPlayingInfoCenter`, `MPRemoteCommandCenter` and `interruptionNotification` are not used.

### Staying alive

12. **iOS** lets the app run while it sounds. While speech is prepared nothing does, for up to 10 s, so a background task holds the app
    then. It has a limit, too. When the system ends it, the app pauses as by the button, so that `make` stops and the lock screen
    is right, and lets the task go at once, before the core has answered: else the system would end the app. Phonon uses no GPU, which would be refused in the background.
13. **Android gets a `MediaSessionService`** of Media3 (`media3-session`, a new dependency) of the type `mediaPlayback`, with one
    `MediaSession` for the process. Its player is none of our `ExoPlayer`s, since each file and `Speak` has its own: it is a
    `SimpleBasePlayer` that shows what `PlayerModel` shows and makes events of the buttons. So files, speech and the way between them are one
    session, and the core stays the only one that decides.
14. **The service is started at the first Play** and is in the foreground while the state is `Playing` or `Preparing`, and 10 minutes
    after that, which is the default of Media3 and its longest. `Waiting` counts as paused, also when the user has pressed Play: a file
    or a model can never come. If the service is no more in the foreground when a long call ends, and Android does not let it come back,
    the sound stays paused. The service opens no library: it uses that of the process, which the activity has opened (16).
15. **The processor is kept awake** by a wake lock in the same two states, and not after them. While something sounds Android does it, but
    not while speech is made and nothing sounds.
16. **When the app is swiped away on Android** it plays on if it plays, else the service ends. iOS ends the app and the sound. Once the
    process is gone, headphones do not start it again, as in koro-swift. Android could do that ("playback resumption"); it would be a
    new feature, and the user does not want it.

### Order

The tests come before the code they test. What cannot be tested without a phone is in step 4.

1. Done. The core: `is_offered`, with the tests of `NowPlayingPublisherTests` on when something is shown.
2. Done. Apple: interruptions, outputs and 10, with a session that a test plays; then Now Playing, on iOS and the Mac, with the rest of
   `NowPlayingPublisherTests`: nothing is told twice, the time only when it strays, and a pause stands still.
   The simulator hands title, folder, art and state to the system, but shows no lock screen for them, and refuses
   `requestToBecomeSystemPrimary` with `internalFailure`.
   Tried by hand on the iPhone 14 Pro with speech, and right: the lock screen, headphones that go, one, two and three presses,
   interruptions, another player. With a file that waits for phase 4, since until then the app itself has no way to get one: the slider
   and the time on the lock screen, and headphones that go.
3. Done. Android: focus, outputs and the wake lock; then the service and its session. The same tests for what the session is told, and
   that each button is the right event, that waiting is no playing, and that one session goes from a file to speech.
   `NowPlaying` decides what the system hears of and when, `SessionPlayer` shows it to Media3, and `PlaybackService` only keeps the app
   alive. What came out differently, or was not known before:
   - **Speech that is prepared is shown as playing, and not as buffering:** for that Android shows a wheel in place of Pause, for as long
     as speech is made. Speech has no time that could run on meanwhile. A file is buffering, for a moment.
   - **Next and Previous need the overflow** among their places, or the lock screen leaves them out.
   - **The time is not sent every 3 seconds,** as Media3 does by itself.
   - **Headphones are listened to only while the user wants sound,** also during a call and while an entry waits for its audio. What the system could not deliver to an app that
     slept comes later, and would stop the next Play.
   - **The service has no intent filter,** so that a button of headphones does not start it once the app is gone. The session is made
     and ends with the service. If the system ends that in a long pause, the lock screen is empty until the next Play in the app.
   - **A lost output closes the sound until the next `Activate`,** which every Play asks for: an older answer of the core, such as another
     chapter, must not sound on the speaker before the core has heard of it. For the same reason an `Activate` that comes before
     the core has heard of it opens nothing, and one that waits for the service closes what was open before.
   - **The focus is looked at again after a failure too,** as after the end: when nothing more in a collection can be played, the core goes
     back to the last one that could and says nothing of the focus.
   - **The app waits up to 2 s for the service** to come to the foreground before it asks for the focus. In the emulator that took 40 ms.
   Tried in the emulator with Android 15 and speech: a call that begins and ends, Pause and Play on a locked phone whose service had left the
   foreground (with 5 s in place of the 10 minutes), one and two presses, and swiping the app away while it plays and while it is paused.
   Not possible there: headphones that are pulled out.
   Tried by hand on the Redmi 10C with speech, and right: the lock screen, one, two and three presses, another player, Play on the lock
   screen after 2 minutes, swiping the app away, a pause during a call, and Bluetooth that is turned off: it pauses, and headphones that
   connect while it plays take the sound over. AirPods taken out of the ears stop nothing on Android, as in Spotify: that is no lost
   output, they stay connected.
4. By hand on both phones: a call, an alarm, another player, headphones pulled out during a file and during speech, two and three presses,
   the lock screen, swiping the app away.
5. Long listening on a locked phone. **Half an hour on the Redmi 10C is done** (28 December 2026): 28.5 minutes of speech on the speaker, 27 of
   them with the screen off, on a cable while Android was told that there was none (`dumpsys battery unplug`), one look a minute.
   - The app was not stopped, while the system ended others for want of memory. No setting of MIUI was changed for it.
   - The player never stopped inside a chapter. Two chapters followed by themselves, with 0.8 and 0.6 s between the two sounds.
   - Memory between 343 and 519 MB, without growth. The battery had 29 °C at the end, and Android reported no heat.
   - The log has two short underruns of the phone's sound output, 2 s after the power button was pressed, and none after that.

   **Open until the release:** ordinary listening on each phone, locked and not on a cable, for an hour or more. It is to show what half an
   hour on a cable cannot: the use of the battery, deep sleep, and memory that grows slowly. It holds up no other work.

## Settled here

1. **When a place is stored.** While playing every 15 s; at once on a pause, a seek, another entry, the end, the
   background and quitting; and when the user read on or chose a place. A place that arrived from another device moves
   paused sound and never sound that plays. The same place is not noted again, with one exception: if another one arrived
   while the sound played, the pause notes its own, which is what the user heard last.
2. **A place that could not be stored** is known to the library all the same and is tried again. The user is told once.
3. **The core stores.** The app only gives it the time to: `store()`. No app has to know what belongs into one change.
4. **Play does not wait for the audio session** of iOS; for Android see 11 under "Away from the screen". The sound starts, and if the activation fails it is shown paused.
   Interruptions go on only when the system says so and the user did nothing meanwhile. On Android the app reports the
   loss of focus as these events too: the handling built into Media3 stays off, or two rules would answer.
5. **One word with its time:** `TimedWord` in `koro-book`, for the store, speech, alignment and both apps. `WordTiming`
   goes.
6. **The core knows voices and speeds, not Phonon.** `koro-speech` gets a trait: the voices, and `speak(text, from, voice,
   speed)`, which gives sound and groups of words. Speed 1 is the engine's own; Phonon turns it into its `duration_delta`
   by the steps of koro-swift. A voice names its engine. A text outside books has the voice of the app, which the app
   tells with an event at launch and when it is changed (3b). The FFI type `Phonon` goes, and the two test apps move to
   the new one.
7. **The sound of speech is kept in the core** (3b): up to 2 minutes ahead at the rate that is heard, refilled at 1
   minute, and 30 s back. Then jumps inside it, the end of a chapter and the refill are one code and not two. The rest is
   under "Speech".
8. **What played last is a row of the library** (`playing_entry`), as `UserDefaults` had it. It stays on its device and is
   in no manifest. The format has just changed and is on no device yet, so this costs nothing now.
9. **The library is opened by the process, not by a window.** On Android the activity calls `LibraryModel.open()`, and the
   service of 3c uses the library that is open. On Apple `Launcher` opens it from the app and no more from the `.task` of a window. A failure is still shown by
   the first window.

## Order of the work

- **3a, a file:** noted places in the library; the machine with the tests for files, moves, places, readers and changes of
  the library; then `KoroPlayer`; then Apple with `AVPlayer`; then Android with Media3. `koro-cli library FOLDER align`
  aligns a recording and puts it into a test library.
- **3b, speech:** the trait and the buffer; the tests of `BookSpeechPlaybackTests` and `EntrySpeechTests`; sound on both
  systems; a jump on the Redmi (see "Measured").
- **3c, away from the screen:** the service with one `MediaSession` for files and speech, Now Playing, headphones,
  interruptions.

Waiting for a job, aligning, fetching and "Choose File…" come with phase 4. Until then a chapter whose audio is the user's
file, and is not here, waits and says so.

## How it is tested

The tests of koro-swift come first, against the machine alone: events in, commands and shown values out, with a time the
test sets. From the merge comes one more: **random histories**, with reports that are late, doubled or missing, times and
ends from before a seek that carry its number, confirmations that never come, `store()` that runs late, overlaps with new
events or fails, and changes of the library in between. After every event has to hold:

- Sound that plays belongs to the entry that is shown.
- After a pause nothing sounds until the user or the end of an interruption starts it.
- A place that is noted was heard, read to, or chosen: by a seek, a skip, a note, or the start of a chapter that Next,
  Previous or the sound itself went to. A chapter opened from the contents notes nothing before the user reads or plays.
  No report of the sound moves a place back.
- A reader that opens now is at the later one of the last place noted and the one stored.
- Audio, text or a deletion that comes between a note and its storing loses no place that still means something.
- Once storing works again and one more event came, every last place is stored, with the date it was noted at.

The machine is tested with a real library and a model of a player (`koro-playback/src/tests`). `KORO_SEED=n KORO_COUNT=m
cargo test any_history` tries other histories. In them the app also quits and is started again, models come and go, and a
button that is shown as one that works has to do something. They found seven faults that no written case had. One they missed:
after a jump the engine went on with the old text, up to its two minutes. The model of the engine looked its text up anew each
time, while the real one keeps it until the call returns. The test app showed it in the emulator, and now the histories keep it too.
Three more came on 29 December from some thousands of new histories, all of them places that were lost: a skip in a chapter that was
never played, when its new audio came at that moment; reading back to the last word with a time, from the sound after it; and
reading on in the rest without times, in audio that was heard to its end and not loaded yet. So the rules for the start of the sound got a
table, and a test that goes through all of it: `docs/playback-start.md`.
Not ported: the tests of restores, which are not here yet. Those of what the system shows come with 3c.

Each rule that is new here gets a written case, since the merge has shown that random histories alone miss too much.

## Measured

A chapter of 56 minutes with 46,000 characters and 8,757 words, on the Mac with a release build (28 December 2026).

| Event | Time |
|---|---|
| Opening a reader, or reading on while paused | 4.5 to 5 ms |
| Play, a seek, a pause, a tapped word | 1 to 1.5 ms |
| A change of the library that touches the chapter | 2.3 ms |
| `Time`, 20 times a second | 0.004 ms in the median, 0.006 in 99 of 100; 1.2 ms when the place is noted |

Nearly all of it is reading the entry with its words (`Library::track`, 1.4 ms), which some events do more than once. That
is short enough on a queue of its own, so nothing is kept in memory for it.

After its end, `AVPlayer` takes a third of a second to sound again (on the Mac).

In the emulator, with a debug build, an MP3 of 56 minutes (30 to 50 MB) is ready after half a second, since its frames are
counted first; an M4A does not need that.

**Speech on the Redmi 10C** (28 December 2026), measured with the test app: Phonon on the CPU with 4 threads, no reader open.

| What | Result |
|---|---|
| First sound at the start of a chapter, with the loading of the model | 1.3 to 1.4 s |
| The same with the model there | 0.3 s |
| A jump to a word, 14 places of a long chapter | 5.4 s in the median, 3.5 to 10.6 s |
| Speed of the engine | 2.4 to 2.5 times real time, so 2 times speed has little to spare |
| The engine stops after a pause | 0.3 to 0.6 s |
| Memory at its highest | 470 to 500 MB |

A jump takes so long since its group has to be whole before anybody knows when the word is spoken. Tried in the app
that is acceptable, and it stays: speech is heard from the chosen word and not from the start of its sentence. Memory
with the reader open is not measured yet.

**Speech on the iPhone 14 Pro** (the same day and test app), Phonon with Core ML:

| What | Result |
|---|---|
| First sound with the loading of the model, the first time after the app was installed | 10.5 s |
| The same at the next start | 1.3 s |
| The start of a chapter with the model there | 0.05 s |
| A jump to a word, two places | 0.15 and 0.54 s |
| Speed of the engine | 25 times real time |
| The engine stops after a pause | 0.03 s |
| Memory at its highest | 164 MB; 82 MB without the model |
