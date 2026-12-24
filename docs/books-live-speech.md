# Phase 4b design: speaking on the fly

Status: **built** (2026-12-21), except preparing models ahead (decision 13). Part of [the book support plan](books-plan.md), Phase 4b. It
builds on [the Phase 4a design](books-speech.md) and changes two of its decisions (see "Changes to 4a"). Measurements:
[experiments/books/MEASUREMENTS.md](../experiments/books/MEASUREMENTS.md#direct-playback-of-existing-synthesis-buffers).

Play in a chapter whose audio file is not here speaks it at once, from the place the user chose. The engine speaks
just ahead of the listener and keeps nothing. Lasting audio is still made only by the generate commands of the
book's audio screen (Phase 4a).

## The product choice

**Speech on the fly is listening, not generation.** Nothing it speaks is saved: no file, no audio hash, no word
timings on the entry. Only the place is saved, as a text position. A user who wants the book's audio on the device,
to listen offline without the engine or to sync it to another device, generates it explicitly on the audio screen.

This answers the plan's open question ("Decide whether chunks are kept"): they are not. The other answer, turning
every listen into a chapter's audio file, required generating the text before the listener's place, assembling the
file after jumps, storing and resuming partial audio, and installing a file in the middle of listening. None of that
is needed now.

## What exists and is reused

| Part | Today | In 4b |
|---|---|---|
| `TTSService` with Kokoro and Phonon | writes PCM to CAF and collects word timings | delivers PCM and timings to either the file writer or the session |
| `PlaybackSession` | plays a file through `AVPlayer`: rate, seeking, chapters, Now Playing, positions, interruptions | the same session also plays a stream, through `AVAudioEngine` |
| `SpeechWork` | runs one speech job at a time, with priorities | runs the stream as its *listen* work |
| `AudioQueue` | queues generation and alignment, including generation ahead | keeps explicit jobs and alignment, drops automatic generation ahead |
| `AudioLibrary`, sync, backup | lasting audio | unchanged |

There is one synthesis path with two consumers:

```
TTSService (Kokoro / Phonon): PCM + word timings
    ├── CAF → M4A → install        (generate commands, 4a)
    └── PlaybackSession → AVAudioEngine   (Play, 4b)
```

Measured on an iPhone 14 Pro (Release build, a 4,896-word chapter), feeding the existing buffers straight to
`AVAudioPlayerNode` with no other change:

| | Kokoro | Phonon |
|---|---:|---:|
| First sound, model warm | 0.55 s | 0.66 s |
| First sound, first use after launch | 16.3 s | 10.7 s |

These warm starts met the 2 s target at the beginning of one chapter. Starting at a chosen word and
refilling the buffer still need measurement. With the screen locked both engines sustained 9–11× real time.

## Requirements

1. One synthesis path for every entry and chapter. Speech on the fly uses the existing engines, text preparation and
   passes, unchanged.
2. One playback session for files and streams. No second session, Now Playing, chapter logic or pause handling.
3. One queue and its rules. The stream is not a job: it is never stored, never resumed and never synced.
4. No format for partial audio. No change to the data model, sync or backup for speech on the fly.
5. The engine works only to keep a bounded lead ahead of the listener, not as fast as the device allows.

## Decisions

### When Play speaks on the fly

1. **Play speaks on the fly when the chapter has no playable file here and its source is *book*.** This covers a
   chapter with no audio, and audio that is missing or freed here. A file that is here always wins, current or
   outdated. A chapter whose source is *user file* behaves as in 4a: it waits for its alignment or offers "Choose
   File…". A chapter whose voice needs a model this device lacks waits with the model's download, as a blocked job
   does in 4a. Continuous playback applies the same rule at every chapter boundary.
2. **The stream uses the book's current voice and speed.** If the user changes them while listening, the stream
   starts again from the current word with the new settings.

### The stream

3. **Synthesis starts at the sentence that holds the place,** with the chapter's text from there to the end, through
   the same `TTSService` path as today. Playback starts at the word itself: audio before the word's start time is
   dropped when timing is available. Starting at a sentence may change pass boundaries. Compare pronunciation,
   pauses and intonation with full-chapter synthesis, including after a refill.
4. **Fill and refill.** Aim for 2 minutes of listening ahead at the current rate. At 2× that is 4 minutes of
   24 kHz mono float PCM (about 23 MB), plus 30 seconds of audio for skipping back and room for the last pass.
   Once the lead is full, finish at a native synthesis boundary and return. Callbacks never wait for buffer space.
   When the lead falls to 1 minute, start again at the next unspoken sentence. Recheck the lead on rate changes.
   - Keep the end of the completed source range in chapter UTF-16 coordinates in memory. A PCM callback or the
     last timed word alone cannot identify this boundary. If a sentence spans passes, continue from the first
     unspoken part of that sentence. Step 2 must verify exact continuation for each engine, including Phonon
     groups that deliver many PCM buffers before word timings.
5. **Across chapters.** If the lead reaches the end of a chapter, apply decision 1 to the next primary chapter.
   Prepare its stream or file for continuous playback. Advance the saved place only when playback crosses over.
6. **Jumps and pause.** A seek, skip or tap inside the buffer plays from there. Outside it, cancel synthesis and
   start at the new place (decision 3). Pause stops synthesis and releases the engine, retaining buffered audio
   and its continuation point. Discard incomplete output that would be repeated on resume. Stop, leaving the
   book or closing the session cancels the stream and frees its buffer.
7. **Word timings.** Kokoro maps words into chapter coordinates pass by pass. Make the existing
   `SynthesizedWordTiming.align` incremental for Phonon, sharing punctuation handling, monotonic intervals
   and interpolation of untimed words with file generation. Offset ranges back into the full chapter.
   If a group has no timings, play it without highlighting and resume highlighting when reliable timings return.
   If the chosen word cannot be located, play from the sentence start and retain the requested text position
   until a reliable word is available. Missing timings must never stall playback or determine the refill point.

### Playing a stream in the session

8. **`PlaybackSession` plays either a file or a stream.** `AVPlayer` stays for files. A stream plays through an
   `AVAudioEngine` with an `AVAudioPlayerNode` and a time-domain `AVAudioUnitTimeEffect` for the rate. In the device
   check, `AVQueuePlayer` took extra time between items at 1.5× and 2×. Keep the existing calls for play, pause, rate,
   time, seek and end. The audio session, interruptions, route changes, Now Playing and the chapter logic stay as
   they are.
9. **The place is a text position.** No audio exists, so no seconds are saved. The session saves the chapter's
   `textOffset` and the book's reading place by the existing rules, from the word being heard. Resume, relaunch and
   another device continue from that text place: by the file's timings where a file exists, by a new stream
   otherwise.
10. **Time and progress.** The chapter's duration is unknown while streaming. The player bar shows progress by
    text, the word's offset against the chapter's length, with no total time, and dragging seeks by text. Skip moves
    by seconds inside the buffer and by text beyond it, at the speech rate measured so far. Now Playing shows the
    elapsed time within the buffer, no duration and no position scrubbing. Skip, next and previous work as for files.
11. **Waiting for the first sound.** Until the first audio of the place is ready, the session is *preparing*: the
    mini-player and Now Playing say "Preparing speech…". If the lead ever runs out, the same message shows and
    playback resumes by itself.

### Engine and queue

12. **The stream holds `SpeechWork` only while preparing or playing.** It uses *listen* priority, including
    between refills. A running *batch* job is interrupted under 4a decision 4. Starting it between refills would
    repeatedly discard its progress. Pause or stop releases the engine so the queue can run, subject to 4a's
    background rules. Resume reacquires *listen* priority and can interrupt a batch job again. Play buffered
    audio immediately and refill from the saved continuation point when needed.
13. **Warm-up.** Cold start is 16 s for Kokoro and 11 s for Phonon, against 0.6 s warm. Kokoro compiles and opens
    the models of each bucket on first use (`KokoroPipeline`, `prepareForBucket`), and keeps open models in memory.
    The plan is to compile on installing a model pack, load the models a stream needs when a book without audio
    opens, and prepare the remaining buckets in the background at low priority. Step 1 confirms the cause and
    measures each operation before this is settled.

### Background

14. **In the background, the stream goes on while the app plays** (the `audio` background mode). This changes plan
    decision 8 for the stream only; generation jobs still stop in the background as in 4a. Every model the stream
    loads in the background is loaded without the GPU: the hybrid generator is already off, and
    `loadFlexibleProgram` and any other `.cpuAndGPU` model use `.cpuAndNeuralEngine` or `.cpuOnly` while the app is not
    active. Also check models already open when the screen locks. Reload GPU-dependent models without the GPU
    before using them in the background. The locked test started both engines in the background.
    At 9–11× synthesis speed, 2× playback needs roughly 18–22% active synthesis time in steady state.
    Continuous generation reached serious thermal state after about 6 minutes. Check heat and battery with
    actual refills in the two-hour test.

15. **Continuous playback prepares one chapter in memory.** With 30 seconds of listening
    left at the current playback rate, prepare the next primary chapter. For speech, wait
    until synthesis of the current chapter has finished. A local file gets a paused
    `AVPlayer`. Otherwise, a book voice with its model installed gets a `LiveSpeech`
    producer without a playback clock. It takes the listen slot and fills the usual bounded
    buffer. A user file without audio or a missing model waits for the normal Play decision.
    No queue job, file, saved place or listening history is created by preparation.
    Pause, a rewind outside the window or disabling continuous playback cancels preparation.
    Recheck the target at the boundary. If it changed or preparation failed, use normal Play.

## Changes to 4a

- **Decision 7 (Play).** "No audio, source *book*: queues generation and waits" becomes "speaks on the fly". The
  same applies to missing and freed audio with source *book*: Play speaks on the fly, and the row still offers to
  fetch or generate the audio.
- **Decision 5 (generate ahead) is removed.** It generated the next two chapters while the app was active, competed
  with the stream for the one engine and heated the phone. Lasting audio is made only by the generate commands. The
  *ahead* origin and priority go with it.

Everything else in 4a stays: the queue, the audio screen, alignment, freeing and fetching audio, sync and backup.

## Implementation steps

### 1. Warm-up (device study, time-boxed)

On an iPhone 14 Pro, Release build:

- Cold start split into compiling, loading and the first inference, for each engine: on the first launch after
  installing a model pack, on a second launch, and after the engine is unloaded.
- The first and a repeated synthesis for each Kokoro bucket, and for Phonon's prefill sizes.
- The time to prepare every model ahead, and memory before and after.

Settle decision 13 from the results and record them in the measurements.

### 2. The stream in `TTSService`

- Synthesis from a text offset (decision 3), delivering PCM and word timings to a consumer. `makeAudio` becomes one
  consumer, its output unchanged.
- Reuse incremental word alignment for Phonon (decision 7). Stop at the upper threshold and restart at the
  lower one without blocking callbacks (decision 4). Verify each engine exposes a usable source boundary.
- Test repeated refills for skipped or duplicated words, including long sentences, Unicode, repeated phrases
  and missing timings. Check chapter-relative ranges, playback without highlights, and unchanged file output.
  Measure refill latency separately from first sound.

### 3. The session

- Stream playback through `AVAudioEngine` in `PlaybackSession` (decision 8), the buffer and its lead, jumps, chapter
  boundaries, preparing (decisions 4 to 6, 11).
- Play's rule (decision 1) and the changes to 4a: no queued generation on Play, generate-ahead removed, the queue
  holds while a stream plays (decision 12). The settings change (decision 2).
- Places, the player bar, skips and Now Playing (decisions 9 and 10). Highlighting from the stream's timings.
- Tests with fake speech: Play in a chapter without audio speaks from the word; a jump outside the buffer starts a
  new stream there; continuous playback goes from a streamed chapter to one with a file and back; pause keeps the
  buffer and a stop frees it; the saved place is text only.
- Fill the buffer, pause, cancel and immediately start another stream. Verify no hang or stale audio. Also
  start a batch job during pause and verify that resume interrupts it and continues at the right word.

### 4. Background

- Decision 14: the stream in the background, models without the GPU, including locking after loading in the foreground.
- On a device: two hours on a locked iPhone across chapters without audio, with `thermalState` and battery noted.

## Tests on a device

- With each warm engine, start at a chosen word in the middle of a chapter and jump to a distant word.
  Aim for 1 s to speech with highlighting. Allow up to 2 s for each action. Set the cold target after step 1.
- A book without audio plays for two hours on a locked iPhone, across chapters.
- A chapter with a file and the next without one: playback moves from the file to the stream and back without a
  wait.
- The app is killed while streaming. On reopening, the place is the word that was being heard.
- The playback rate sounds the same from a stream as from a file.

## Open questions

- Warm-up: what to prepare and when (decision 13), after step 1.

## Decision log

- 2026-12-22, step 4. The developer checked speech on the fly with the screen locked on a device: it works. Engine,
  duration, heat and battery were not recorded. No code was added for decision 14: the Kokoro pack ships a folded
  generator that runs without the GPU and serves when the hybrid one is off.

- 2026-12-21, entries outside books. Play speaks an entry without audio with the app's voice and speed
  (Settings → Voice, kept on the device, Phonon until the user chooses). An entry whose audio exists but is not
  here still fails as missing. Continuous playback in a collection still passes over entries without audio.
  Editing the text or changing the voice restarts the speech at the current word. Audio asked for on one entry
  has the *request* priority: before a book's batch, interrupted by listening. Not yet checked on a device.

- 2026-12-21, step 3d. Implemented decision 15. The 30-second window allows time for
  the measured cold starts while limiting work if the listener stops. A chapter shorter
  than the cold start can still leave a wait. Both engines reused prepared audio across
  file → speech → speech → file on the iPhone (see `experiments/books/MEASUREMENTS.md`).

- 2026-12-21, step 3c. The reader highlights the streamed word in projected UTF-16 coordinates.
  The session saves its text offset at the same checkpoints as file playback. The player bar
  seeks by chapter text. A word tap or skip reuses buffered audio when possible. Beyond the
  buffer, skips estimate distance from timed text, initially using 15 UTF-16 units per second
  at 1× until timings arrive. Now Playing publishes elapsed stream time with no duration
  and disables absolute seeking. Device checks are in `experiments/books/MEASUREMENTS.md`.

- 2026-12-21, step 3b. `PlaybackSession` uses `LiveSpeech` when the book supplies the voice
  and there is no playable file. Each Play holds a separate `listen` request in `SpeechWork`,
  even between fills, so an explicit job for the same chapter stays queued. Pause releases
  that request and keeps committed PCM and the continuation. A voice or synthesis speed
  change starts a new stream at the last known word. The audio queue keeps explicit jobs
  and alignment only. Removed the ahead window, priority and job origin. A missing model
  blocks the stream and the reader offers its download. Overflow cancels the request and
  reports a playback failure. Text position persistence, reader highlighting, skips and
  the player controls follow in 3c. Preparing the next chapter in advance follows in 3d.

- 2026-12-21, step 3a. `SpeechBuffer` tracks chapter frames across fills and keeps 30 seconds
  behind the cursor, rounded to PCM chunks. `SpeechPlayer` schedules up to two seconds from it.
  The session will drive the player and request fills in step 3b. Phonon 0.10.0-koro.1 uses
  tokenizer offsets for source mapping. Its Core ML path still speaks without a map if
  `TimestampPlan::new` fails, reporting only the final boundary. As a safety limit, more
  than 120 seconds of PCM in **one uncommitted group** invalidates the fill and signals
  `onOverflow`. The session must cancel the producer and surface the error. This limit is
  independent of playback rate and the normal listening lead.

- 2026-12-21, step 2. `TTSService.stream` takes a projected chapter and a UTF-16 word or resume
  offset. Kokoro carries Misaki source ends through normalization, compound joining and bucket
  retries. Phonon 0.9.0-koro.2 reports contiguous UTF-8 ranges after audio and timings. Convert
  them to chapter UTF-16 before committing each group. Without a source map Phonon reports only
  the final boundary, so this case can exceed the lead target. The caller owns the lead, drops
  uncommitted PCM on cancellation and requests the next fill at the returned offset. See the
  [iPhone measurements](../experiments/books/MEASUREMENTS.md#phase-4b-step-2--native-refill-boundaries-on-iphone).
- 2026-12-20: a first draft made every stream into the chapter's lasting audio: its own text pieces, a cache of
  pieces with an index, generation of the skipped start of the chapter, assembly after jumps and resumption. Dropped
  on 2026-12-21: keeping streamed audio was never a goal. The device checks made for that draft remain in the
  measurements.
- 2026-12-21: speech on the fly keeps nothing; it is a second consumer of the existing synthesis inside the existing
  session. Play in a chapter without a file here speaks on the fly; generate-ahead is removed; lasting audio comes
  only from the generate commands.
