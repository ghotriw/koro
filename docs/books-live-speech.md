# Phase 4b design: speaking on the fly

Status: **draft** (2026-12-20), revised after two reviews; step 1 may start, the rest waits for its results. Part of
[the book support plan](books-plan.md), Phase 4b. It builds on [the Phase 4a design](books-speech.md), whose
decisions hold unless a decision below names one it changes. Plan decisions 5 (the position is a text position) and
12 (a chapter's source, audio, job and local file are independent) apply as written.

In Phase 4a, Play in a chapter without audio queues its whole-chapter generation and waits: about a minute for a
27-minute chapter with the app active, and on a locked iPhone it does not start at all. Phase 4b makes speech start
within a second or two. The chapter is generated in pieces with fixed boundaries, and the session plays each piece as
soon as it is ready. Generation starts where the user listens, keeps a lead ahead of them, prepares the start of the
next chapter, and only then fills in the rest. When every piece is ready, they become the chapter's lasting audio, as
a 4a job would have made it. While the user listens on a locked iPhone, generation goes on for the chapter being heard
and the one after it.

Targets, on an iPhone 14 Pro, for each engine:

- With the app active: the first sound within 2 s of Play in a chapter without audio, from its start or from a
  chosen place, and within 2 s of a jump to a place that is not generated yet. Cold start (the engine not loaded) is
  measured and reported separately.
- Continuous listening never stops for speech that is not ready, unless the user jumps to a place that is not
  generated yet, including across chapter boundaries.
- On a locked iPhone: a book whose chapters have no audio plays for two hours across chapters.

## Today

- Speed without the GPU is not a problem. Phonon runs through PhononTTS: Core ML on the Neural Engine plus the CPU,
  never the GPU. The Phase 0 figure of about 27 times real time already excludes the GPU. Kokoro without its hybrid
  Metal generator runs at RTF 0.12 to 0.15 on the Neural Engine, about 7 times real time
  (`experiments/coreai-tts/BENCHMARKS.md`, branch `coreai-tts-spike`). Nobody has yet measured generation with the
  app in the background or the screen locked.
- `TTSService.makeAudio` renders a whole entry into one CAF, then encodes it to M4A, hashes it, and returns a staged
  result that `install` puts in place.
  - Kokoro renders the pieces of `splitIntoParagraphs` in text order: paragraphs, and sentence groups of at most
    2000 characters for longer ones (`TTSService.swift:783`). Each piece is rendered on its own (`TextChunk` splits it
    into model passes).
  - Phonon speaks the whole text in one `speakWithWordTimestamps` call. Its audio and words are streamed through
    callbacks.
- Word timings are mapped into the projection's UTF-16 coordinates while rendering (`findRange` from a moving start),
  with times offset by the audio written so far.
- `PlaybackSession` plays one file through one `AVPlayer` and one `AVPlayerItem`. Its time, rate, seeking,
  end-of-item handling, Now Playing and saved positions all assume a single file whose duration is known.
- The session's `waiting` state, `PlayDecision` and the queue's *listen* priority (4a decisions 3, 4 and 7) decide
  what Play does in a chapter without audio. *Listen* lasts only while the session waits. `SpeechWork` runs one
  speech job at a time.
- On iOS, going to the background cancels the running job and queues it again (4a decision 15). A job restarts from
  the beginning after any interruption (4a decision 4). `TTSService` turns off the hybrid generator when the app is
  not active, but `KokoroPipeline.loadFlexibleProgram` still loads with `.cpuAndGPU`.
- `Info.plist` declares the `audio` background mode, so the app keeps running in the background while it plays.

## Decisions to review

### Pieces

1. **A chapter's generation is made of pieces with fixed boundaries.** A piece is a run of whole sentences in one
   paragraph, of at most N characters, where N is set per engine by step 1 (candidates: 150, 200 and 400). The piece
   list is a pure function of the chapter's projection, the engine and the splitting rule's version. It never depends
   on the order of rendering, on jumps or on how the chapter was listened to. Pieces are numbered in text order.
2. **Every generation job renders pieces, live or not.** There is one way to generate a chapter, not two. A job
   without a listener renders them in text order, by decision 4. When all pieces are ready, their PCM is fed in text
   order into one AAC encoder, with no merged CAF in between, then hashed and installed as today. The origin and sync
   are unchanged; the install checks of 4a decision 14 hold, except that the settings are the job's own
   (decision 11).
   - **The audio differs from today's.** Smaller pieces move the boundaries between independent synthesis calls, for
     Kokoro too, which can change pauses, intonation and duration. Phonon speaks one piece per call instead of the
     whole text. Step 1 checks both by listening and chooses each engine's N. If Phonon's seams are audible at every
     candidate size, Phonon gets larger fixed pieces (whole paragraphs, for example) and its own first-sound target.
     Boundaries never depend on jumps.
3. **Pieces are kept in `Caches/Speech/<entry id>/<job token>/`,** one folder per job (`AudioJob.token`, which
   survives an interruption and a relaunch). A new job of the same chapter gets a new folder, so it never touches the
   pieces an earlier job's audio is still played from. The folder holds one CAF per piece and a JSON index. The
   folder is local, never synced or backed up, and the system may purge it.
   - **The index** records the cache's identity: the text identity, `speechInputHash` (projection version,
     `renderedTextHash`, voice, speed, the engine's model version) and the splitting rule's version with the engine's
     N. For each ready piece it records its text range, sample count and word timings in chapter coordinates, with
     times from the piece's start.
   - **Writes are atomic.** A piece's CAF is written under a temporary name, then renamed. The index is rewritten to a
     temporary file and renamed only after that. A piece that is not in the index does not exist.
   - **On resuming,** every piece in the index is checked: the file exists, its real length equals the recorded
     sample count, and its range matches the piece list. A piece that fails is rendered again. An index whose
     identity differs from the job's discards the whole folder.
   - **The space check** before a job starts or resumes (4a decision 17) counts only what is still missing: the
     pieces not yet ready, plus the M4A, plus the margin. The peak is the pieces plus the M4A, with no merged CAF.
   - **Lifetime.** The folder is needed while its job may still render into it, or while the session plays from it
     (decision 12). It is deleted when neither holds any more: after the install once the session no longer plays
     these pieces, when the user cancels the job and nothing plays them, when the check before start removes the job
     (4a decision 8), and with the chapter. At launch, any folder whose job token is not in the queue is deleted.
   - **This changes 4a decisions 4 and 15:** an interrupted job, whether by priority (decision 5), by the background or
     by a relaunch, resumes from its pieces instead of starting over.
4. **What to render next, in this order:**
   1. **The lead:** the pieces from the listener's place covering 2 minutes of real listening at the current playback
      rate (4 minutes of generated audio at 2×). When the chapter ends inside the lead, the lead continues into the
      start of the next primary chapter, under the conditions of step 2.
   2. **The start of the next chapter:** its first pieces up to the same lead, if the next primary chapter qualifies
      for generating ahead as in 4a decision 5: source *book* and no audio at all (`audioHash` nil). A chapter with a
      chosen file, or with missing, freed or outdated audio, is never generated by this order.
   3. **The rest of the current chapter:** missing pieces after the lead, then the missing pieces before the
      listener's place, in text order.
   4. **The rest of the next chapter,** as an *ahead* job (4a decision 5).

   "The listener" is the session while it intends to play this chapter: playing, paused at a place, or waiting. A
   job without a listener renders in text order. The lead is checked after every piece. It is the generator's goal,
   never a condition for playing: playback starts as soon as the piece holding the place is ready, and stops only
   when the next piece to play is not (decision 10).
5. **The order crosses jobs.** One chapter has one job (4a decision 1), so the start of the next chapter belongs to
   another job. `SpeechWork` still runs one job at a time (4a decision 2), but now switches between jobs at piece
   boundaries: when the current chapter's lead is ready and the next chapter needs its start, the current job yields
   after its piece. It keeps its pieces and resumes when the next chapter's start is ready. Because pieces are kept,
   yielding loses no work.
6. **A jump cancels at most the current piece.** When the listener moves outside the ready pieces, by a tap on a word,
   a skip or the scrubber, the piece being rendered is finished if it holds the new place and cancelled otherwise.
   Cancellation is checked after every model pass, not only between pieces. The pieces already rendered stay.
7. **No partial audio in the data model.** The pieces of a job are not the chapter's audio. They have no
   `audioHash`, never sync, and do not count as audio on the audio screen. A chapter whose job is stopped halfway has
   no audio, as in 4a. `AudioVersion` and `AudioPart` stay the target model for Phase 6. This answers the plan's
   question: pieces are kept, but only as the work of one job, and a chapter becomes lasting audio only once every
   piece is ready.

### Priority

8. ***Listen* lasts while the session plays on the fly,** not only while it waits. This changes 4a decision 3. A
   chapter's job has *listen* while the session intends to play that chapter and the chapter has no file here:
   waiting, playing its pieces, or paused in them. The start of the next chapter, in step 2 of decision 4, runs with
   *listen* too. When the session leaves the chapter, the job drops as in 4a decision 3. A *listen* job still
   interrupts *ahead* and *batch* jobs, which now resume from their pieces.

### Play

9. **Play takes the first row that applies, top to bottom**, as `PlayDecision` does. This replaces the table of 4a
   decision 7. Moving to the next chapter in continuous playback uses the same rows.

   | Condition | Play |
   |---|---|
   | The chapter's audio file is here, current or outdated | plays the file, whatever its job is doing |
   | No file here, a generation job queued or running | raises the job to *listen* and plays its pieces from the place |
   | No file here, an alignment job queued or running | raises it to *listen*; the session waits with its progress |
   | Its job is blocked | waits and shows the reason, with the model's download |
   | Its job failed | plays the ready pieces after the place up to the first gap, then waits with the error and Retry |
   | Audio missing here, no job | as in 4a: waits and says the audio comes with the next sync, with the offers of 4a |
   | Audio freed here, no job | as in 4a: offers to fetch it, with the offers of 4a |
   | No audio, source *book* | queues generation (intent *create*) as *listen* and plays its pieces |
   | No audio, source *user file*, a file chosen here | queues its alignment as *listen*; the session waits |
   | No audio, source *user file*, no file chosen here | waits and offers "Choose File…" |

   "Generate" on a missing or freed chapter (intent *regenerate*) queues a generation job, so the second row then
   applies and it plays on the fly.

10. **During playback on the fly:**

    | Event | Playback |
    |---|---|
    | The next piece to play is not ready (the edge) | the live player pauses, "Generating…" in the mini-player and Now Playing; it resumes by itself when that piece is ready. The session stays playing. A lead shorter than 2 minutes alone never pauses it |
    | The job fails | plays the ready pieces up to the first gap after the spoken word, then waits as a failed job (decision 9) |
    | The user cancels the job | stops at once; the chapter is a chapter without audio (decision 9's rows apply on the next Play). The folder is deleted |
    | The chapter's audio arrives (sync, restore, another job) | the job is removed by the check before start or fails its install check; the session keeps playing the ready pieces and moves to the file by decision 12: at the next pause, seek or chapter change, or at the end of the ready pieces that follow the spoken word, whichever comes first. The folder lives until then |
    | The book's voice or speed changes | nothing changes for this chapter: the job keeps the settings of its pieces (decision 11) |
    | The app goes to the background | decision 16 |

11. **A job keeps the speech settings it started with.** This changes 4a decision 14 for generation jobs. A job that
    has pieces finishes with their voice and speed, whatever the book's settings become. Its audio is installed with
    those settings in its origin, and shows as outdated if the book's settings differ. The new voice applies only after
    an explicit regeneration ("Generate Again", or the generate commands for outdated audio). So the speaker never
    changes in the middle of a chapter, and no rendered work is lost. A job with no pieces yet takes the book's
    settings when it starts, as in 4a.

    The settings are stored on `AudioJob` when its first piece is written: engine, voice id, speed and the engine's
    model version. Not in the piece index alone: the system may purge the cache, and `speechInputHash` cannot be read
    back. A job whose cache was purged renders its missing pieces with the stored settings. If the stored model
    version is no longer installed, the job's pieces are discarded and it starts again with the book's settings. The
    stored settings are cleared when the job is queued again by the user (Retry, "Generate Again"). `AudioJob` is
    local and never synced, so this changes no format.

### Playing pieces

12. **A place on the fly is a text position.** No audio exists yet, so no seconds are saved. The session saves the
    chapter's `textOffset` and the book's reading place by the existing rules (plan, "A book's reading place"), from
    the spoken word given by the piece's word timings. When the chapter's audio is installed, the place stays as it
    is. The session moves to the file at the next pause, seek, chapter change or relaunch, or when it reaches the end
    of the ready pieces that follow the spoken word, converting the text place to seconds with the new timings. The
    switch at the end of the ready pieces happens at a piece boundary; it never happens in the middle of a sentence
    being heard.
13. **The player for pieces is chosen in step 1**, between two candidates. Both sit behind the few calls the session
    already makes: play, pause, rate, time, seek and end. Interruptions, route changes and the audio session stay in
    the session.
    - **`AVQueuePlayer`** with one item per ready piece, appended as pieces arrive. It keeps the file player's rate
      and time-pitch algorithm, so the two kinds of playback sound the same. The session's handling of the end of an
      item must learn that a piece's end is not the chapter's end, but that logic changes either way.
    - **`AVAudioEngine`** with an `AVAudioPlayerNode` scheduling piece files back to back and an
      `AVAudioUnitTimePitch` for the rate. Gapless by construction; its time-pitch may sound different from
      `AVPlayer`'s.

    `AVQueuePlayer` is chosen if it plays consecutive piece CAFs without an audible gap at 1×, 1.5× and 2×, since it
    keeps the two kinds of playback closer. Otherwise `AVAudioEngine`, with its time-pitch setting chosen to sound
    closest to the file player.
14. **Time and progress on the fly.** The chapter's duration is unknown until every piece is ready, so:
    - The player bar shows the chapter's progress by text: the spoken word's offset against the chapter's length,
      with no total time. Dragging seeks by text (decision 6).
    - Skip back and forward move by seconds inside the ready pieces. Past the last ready piece, they move by text at
      the estimated rate (`SpeechSpace.charactersPerSecond`), and the place becomes a jump.
    - Now Playing shows the elapsed time within the ready pieces before the spoken word, no duration, and no position
      scrubbing. Skip, next and previous work as for a file.
15. **Highlighting and following use the piece's word timings.** They are already in chapter coordinates, so the
    reader highlights and follows as with a file: the current piece and the time within it give the word. The timings
    belong to the job, not to the entry, so the invariant on current timings holds: they are never saved with the
    entry until the install.

### Background

16. **In the background, generation goes on while the app plays.** This changes 4a decision 15 and plan decision 8
    for these jobs.
    - While the session plays a chapter of a book (on the fly or from a file) and the app is in the background, the
      order of decision 4 continues for the chapter being heard and the next primary chapter without audio. Their
      jobs keep *listen* by decision 8, or the next chapter's job runs with *ahead* when the current chapter plays
      from a file.
    - Other jobs, further *ahead* and *batch*, are cancelled as in 4a and resume from their pieces when the app is
      active.
    - When the session pauses or stops in the background, nothing plays, and iOS may suspend the app. The running
      job is cancelled before the background task expires, keeps its pieces, and resumes when the app becomes active
      or when playback resumes.
17. **No GPU in the background.** Every model a job loads in the background is loaded without the GPU: the hybrid
    generator is already off, and `loadFlexibleProgram` and any other `.cpuAndGPU` model get `.cpuAndNeuralEngine`
    or `.cpuOnly` while the app is not active. A model already loaded with the GPU is loaded again for the
    background, or the job does not use it there. Step 1 finds which Kokoro models this concerns and whether a
    Neural Engine model loaded in the foreground keeps working when the screen locks. Phonon needs no change.
18. **No cap beyond the order of decision 4.** At 7 to 27 times real time, a chapter is ready long before it is heard,
    and the engine then rests. If the two-hour locked run in step 5 shows heat (`thermalState` serious) or drains the
    battery noticeably, steps 3 and 4 of decision 4 are postponed under heat until the lead runs short, and this is
    recorded here.

### Unchanged

19. One job per chapter (4a decision 1), the check before start (4a decision 8), the install checks apart from
    the job's own settings (decision 11), the space checks as counted in decision 3, sync, backup and the audio screen's commands. On the
    audio screen, a chapter generated on the fly shows its job as any other: "Generating · 40 %".
20. **Book chapters only.** Ordinary entries keep their "Generate Audio…" command and the wait. Speaking them on the
    fly needs the same pieces and player, and can follow once books work, if it is wanted.

## Implementation steps

### 1. Device check (time-boxed: one session)

On an iPhone 14 Pro, through a debug action in the app, not a separate benchmark:

- Pieces of 150, 200 and 400 characters, for Kokoro and Phonon: the first sound on a cold start (engine not
  loaded), on a warm start, and after a jump to an ungenerated place. Listen to the seams between pieces at each
  size, against today's audio of the same chapter. This sets each engine's N (decisions 1 and 2).
- `AVQueuePlayer` against `AVAudioEngine` on consecutive piece CAFs at 1×, 1.5× and 2×: audible gaps, and whether
  the rate sounds the same as the file player's (decision 13).
- With the screen locked during playback, for 20 minutes per engine: generation runs, its speed, `thermalState`.
  Which Kokoro models fail or fall back without the GPU (decision 17).

Record the results in `experiments/books/MEASUREMENTS.md` and settle decisions 1, 2 and 13 here. The two-hour run
waits for step 5.

### 2. Pieces

- The piece list (decision 1). `TTSService` renders a given piece into its own CAF with its word timings, for Kokoro
  and Phonon. The piece store: index, atomic writes, checks on resuming, lifetime, cleanup at launch (decision 3).
  Encoding from the pieces into one AAC writer (decision 2). Cancellation after every model pass.
- The order of decision 4 and switching jobs at piece boundaries in `SpeechWork` (decision 5). Jobs resume from kept
  pieces. A job stores and keeps its settings on `AudioJob` (decision 11).
- Tests: the piece list does not depend on the order of rendering; the encoded audio's length and word timings equal
  the pieces' end to end; a resumed job renders only missing pieces; a piece whose file is short, or missing from the
  index, is rendered again; a changed identity discards the store; the space check counts only missing pieces; the
  order keeps the lead, then the next chapter's start, then the rest; with the lead ready, the current job yields to
  the next chapter's start and resumes; a job started before a voice change installs with the old voice and shows
  outdated; a job whose cache was purged renders again with its stored settings; the folder outlives the install
  while the session plays it, a new job of the same chapter gets its own folder, and folders go at launch when no
  job owns them.

### 3. The live player

- The player chosen in step 1 (decision 13): scheduling ready pieces, rate, time within a piece, seeking inside ready
  pieces, the edge (decision 10).
- Tests, without audio hardware where possible: mapping between a place in text, a piece and a time; the edge.

### 4. The session

- The rows of decision 9 and the events of decision 10. *Listen* while playing on the fly (decision 8). The session
  steers the job's order (decision 4). Places, saving and the switch to the file (decision 12). The player bar,
  skips and Now Playing (decision 14). Highlighting and following (decision 15).
- Tests with fake speech: Play in a chapter without audio starts at the place once its piece is ready; a jump outside
  the ready pieces moves the rendering there; listening from a minute before the end of a long chapter finds the next
  chapter's start ready; a failed job plays to the first gap, then waits with Retry; cancelling the job stops
  playback; audio arriving by sync keeps playing the pieces until the next pause, or until the ready pieces run
  out, then plays the file at the same word; a short lead never pauses playback while the next piece is ready; the saved place is text only until the install.

### 5. Background

- Decisions 16 and 17: the jobs that continue while the app plays in the background, the cancellation when it stops
  playing, the models without the GPU.
- On a device: the two-hour locked run (decision 18), and the postponing under heat if it is needed.

## Tests on a device

- Play in the middle of a chapter without audio, for each engine: speech starts within 2 s at that place, with
  highlighting. A tap on a word far ahead speaks from there within 2 s.
- Play a minute before the end of a long chapter without audio: the next chapter starts without a wait.
- A book whose chapters have no audio plays on a locked iPhone for two hours across chapters. Each chapter becomes
  lasting audio and plays from its file the next time.
- The app is killed during generation on the fly. On reopening, the reading place is where speech was, and Play
  continues from the kept pieces without generating them again.
- The book's voice changes while a chapter plays on the fly: the chapter finishes in the old voice and shows as
  outdated.
- Generation on the fly on iPhone while Mac generates the same chapter: whichever audio arrives first is kept, and
  the other job is dropped by the check before start or by the install checks.
- The playback rate sounds the same on the fly and from the file.

## Open questions

- Each engine's piece size, Phonon's seams and the player for pieces (decisions 1, 2 and 13), until step 1.
- Whether the background needs postponing under heat (decision 18), until step 5.
- Ordinary entries on the fly (decision 20): after books, if wanted.

## Decision log

- 2026-12-20: first draft.
- 2026-12-20: after review: fixed piece boundaries per engine, never shaped by jumps; the audio differs from today's
  and is checked by listening; no merged CAF, pieces fed straight to the encoder; atomic index, checks on resuming,
  the cache's identity includes the splitting rule; the folder lives while the job or the session needs it, and
  leftovers go at launch; the order keeps a lead of 2 minutes of listening at the current rate, then the next
  chapter's start, then the rest, switching jobs at piece boundaries; *listen* lasts while playing on the fly; Play's
  table made complete; events during playback defined; a job keeps the settings it started with, and a new voice
  applies only after an explicit regeneration; a failed job plays up to the first gap; `AVQueuePlayer` and
  `AVAudioEngine` compared in step 1 before the player is chosen.
- 2026-12-20: after the second review: a job stores its engine, voice, speed and model version on `AudioJob` when
  its first piece is written; pieces live in a folder per job token; the session moves to arrived audio also at the
  end of the ready pieces; the lead is the generator's goal and never stops playback; the next chapter's start keeps
  4a's conditions for generating ahead.
