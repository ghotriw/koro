# Phase 4a design: the audio queue and the book's audio screen

Status: **accepted** (2026-12-19, after three reviews). Part of
[the book support plan](books-plan.md), Phase 4a. The plan's decisions 8, 11 and 12, "Position and progress", "Audio
on each device" and the Phase 0 targets apply as written; this document sets the order of work and the decisions
still needed to build them. Detailed checks are in [books-test-scenarios.md](books-test-scenarios.md#speech-and-storage).
Phase 4b ([books-live-speech.md](books-live-speech.md)) changes two decisions here: Play in a chapter of source *book* without a file here speaks on the fly instead of queuing generation (decision 7), and generating ahead (decision 5) is removed. Its window and *ahead* priority no longer apply in 4b. Pausing the stream releases the engine to queued work.

Phase 4a makes lasting audio for a book's chapters without the user generating them one by one: a local queue
generates or aligns chapters, Play in a chapter without audio queues it first and waits, the chapters after the one
being listened to are generated ahead while the app is active, and the book's audio screen (decision 12 of the plan)
shows and manages the audio of every chapter: the book's voice and speed, each chapter's audio and job, generation
of selected chapters, of all of them or from a chapter to the end, a file chosen for each chapter and their
alignment, and freeing audio on this device.

Targets from Phase 0, with the app active on an iPhone, for each engine: no wait between chapters; a chapter without
audio waits about as long as today's generation of that chapter (about 1 minute for a 27-minute chapter on an
iPhone 14 Pro), with progress shown.

## Today

- `TTSService.generateAudio(for:voiceName:speed:)` (`TTSService.swift:349`) generates one entry at a time on the main
  actor: it renders to a CAF in a scratch folder, encodes M4A, hashes it and installs it through
  `AudioLibrary.install`. It holds a background task on iOS and an activity on macOS, and publishes `isGenerating`,
  `generatingEntryID` and `progress`. Progress reaches 99 % before the M4A encoding, which takes about a minute for a
  four-hour chapter.
- The voice and speed come from `GenerationSheet` (`ChapterExport.swift`), remembered in `@AppStorage`
  (`lastSelectedVoice`, `lastSelectedSpeed`). The engine follows from the voice id (`SpeechEngineKind(voiceID:)`).
  Nothing about the voice, speed or engine is stored with the audio.
- `AlignmentBookCreationService` aligns one chapter with an audio file the user picks, through `BookAlignment.run`,
  and refuses to save if the chapter's text or installed audio changed meanwhile (`requireUnchanged`, `CurrentAudio`).
- Both readers offer "Generate Audio…", "Align with Audio File…" and "Realign with Audio File…" and call the two
  services directly. Nothing stops a generation and an alignment from running at once.
- `PlaybackSession` has a `waiting` state: a book's chapter without audio holds the session, and audio installed for
  it starts playback if `playWhenReady` is still set. Nothing makes that audio yet, except the debug action and sync.
- `Entry.importedAudio: Bool?` tells aligned or imported audio from generated audio, with a fallback on the file
  name. `audioHash`, `fileSize` and the word timings travel in sync and backup. A peer fetches audio only when the
  hashes disagree (`SyncEngine.stageOrApplyUpdate`, `SyncEngine.swift:995`), so an entry whose hash matches but whose
  file is gone is never fetched again.
- `AudioLibrary.removeAudio` derives the text position, deletes the file and clears `audioHash`, `fileSize` and the
  seconds.
- `TTSService` turns off the hybrid Metal generator when the app is not active (`appIsActive`); other models still
  load with `.cpuAndGPU`.

## Decisions to review

### The queue

1. **The queue is a SwiftData model in the library store, never synced or backed up.** `AudioJob` (name to settle):
   entry id, kind (generate or align), intent (decision 8), origin (*user* or *ahead*), current priority, state
   (queued, running, blocked, failed), the error or reason, a revision, and for alignment the id of the chosen file
   it was queued with (decision 13). One job per entry at most: the entry id is unique. Sync and backup never list
   it, so it needs no format change; Erase Library and the deletion of a book remove its jobs. A job whose entry is
   gone is dropped when the runner meets it. On launch a `running` job becomes `queued`: work is never resumed in the
   middle, it starts over.
2. **One speech job at a time in the whole app.** `SpeechWork` (name to settle) is the only way to run a generation or
   an alignment, for book chapters and for ordinary entries. Book chapters go through the queue; an ordinary entry's
   "Generate Audio…" or "Align with Audio File…" asks `SpeechWork` directly, with *listen* priority and no stored
   job, and waits for its turn with its progress shown as "Waiting". Ordinary entries get no persistent queue and no
   new screen.
3. **Three priorities, in this order:** *listen*, *ahead* (decision 5), *batch* (the audio screen). Within one
   priority, book order. Origin and priority are separate: origin says who asked for the job, priority says how soon
   it is needed now.
   - A book chapter's job has *listen* only while the session waits at that chapter. When the session leaves it
     (another chapter, another book, stopped), the job drops to *ahead* if the chapter is in the new ahead window,
     else to *batch*; its origin does not change. So at most one book job has *listen* at a time.
   - An ordinary entry's own command has *listen* for as long as it runs.
   - Play or Generate on a chapter that already has a job raises its priority as above and sets its origin to
     *user*, so a recomputed window no longer removes it; it never adds a second job.
4. **A *listen* job interrupts a running job of lower priority**, generation or alignment alike: the interrupted job
   is cancelled and queued again with its current priority, and starts over later. Partial work is not kept, as on
   going to the background (decision 15). Since the job of a chapter the user left drops below *listen*, Play on
   another chapter interrupts it at once; otherwise a four-hour chapter could hold Play for about nine minutes. A
   book's *listen* job and an ordinary entry's command do not interrupt each other: the later one goes next.
5. **Generate ahead: the next two primary chapters** after the session's chapter, while the session intends to play a
   chapter of the book and the app is active. Two, with no setting in the MVP; to be revisited after real use. Only
   chapters with **no audio at all** (`audioHash` is nil) and source *book* are queued. Outdated, missing and freed
   audio is never replaced or regenerated automatically: that is the user's choice on the audio screen.
6. **The ahead window is recomputed** when the session's chapter or book changes and when it stops intending to play.
   Queued jobs of origin *ahead* outside the new window are removed; a running one outside it is cancelled. Jobs of
   origin *user* (Play, the audio screen) stay until they finish, fail or the user cancels them; a job queued by Play
   keeps origin *user* even if the session moves on, with its priority lowered (decision 3).
7. **Play on a chapter** takes the first row that applies, top to bottom. Moving to the next chapter in continuous
   playback uses the same rows.

   | Condition | Play |
   |---|---|
   | The chapter's audio file is here, current or outdated | plays, whatever its job is doing: a failed regeneration never stops listening |
   | No playable audio, its job is queued or running | raises the job to *listen* (decision 3); the session waits with its progress |
   | No playable audio, its job is blocked | waits and shows the reason, with the model's download |
   | No playable audio, its job failed | waits and shows the error, with Retry |
   | Audio missing here | waits and says the audio is not on this device and comes with the next sync (decision 19); offers alignment if the source is *user file* and a file is chosen here, else Generate if the source is *book* |
   | Audio freed here | waits and offers to fetch it from a peer, or alignment or Generate as in the row above |
   | No audio, source *book* | queues generation (intent *create*) as *listen*; the session waits |
   | No audio, source *user file*, a file chosen here | queues its alignment as *listen*; the session waits |
   | No audio, source *user file*, no file chosen here | waits and offers "Choose File…" |

   Generate is offered only for chapters whose source is *book*.

8. **A job states what it is for, and is checked again before it starts.** The intent is recorded when the job is
   queued:
   - *create*: the chapter has no audio. Queued by Play, by generating ahead and by the generate commands.
   - *replace*: outdated audio, named by the `audioHash` the user saw. Queued by the generate commands.
   - *regenerate*: the user's "Generate Again" on a chapter, whatever its audio is.
   - *align*: the chapter's chosen file, named by its file id.

   Every job also records the chapter's `audioHash` when it is queued, nil included. Every time a job is about to
   start (the first time, and after an interruption, a relaunch, a blocked model being installed or a Retry), the
   runner checks that it is still needed: the chapter's `audioHash` is still the recorded one, and

   | Intent | Also required |
   |---|---|
   | *create* | source *book* (the recorded hash is nil) |
   | *replace* | source *book*, the audio still outdated |
   | *regenerate* | source *book* |
   | *align* | source *user file*, the chosen file is the one named |

   A job that is no longer needed is removed, not failed: audio that arrived by sync or a restore, or a change of
   source, is never replaced by a job queued before it. The install check (decision 14) covers what changes while the
   job runs.

### Settings, origin and source

9. **The book's speech settings live on `Folder`:** voice id and speed, with one date for the pair, merged by the
   newer date in sync and carried by backup. The engine follows from the voice. They are set at import from
   `lastSelectedVoice` and `lastSelectedSpeed`. Changing them marks generated audio outdated (decision 11) and queues
   nothing by itself.
10. **What the audio was made with is stored with it**, on `Entry`, replacing `importedAudio`: an origin of
    *generated* (voice id, speed, engine model version, `speechInputHash`) or *user file* (the file's name, for
    display). Set by `AudioLibrary.install`'s caller in the same save as the audio, synced and backed up with
    `audioHash`. Sync, backup and the debug test book set it as the installing side says. No fallback on file names.
11. **`speechInputHash`** is the SHA-256 of the projection version, `renderedTextHash`, voice id, speed and the
    engine's model version (from the model pack manifest). Audio is *outdated* when its origin is *generated* and the
    hash computed from the book's settings now differs. Outdated audio stays and plays until the user generates it
    again. Audio from a user file is never outdated by the book's settings.
12. **A chapter's source, its audio and its chosen file are three separate values.**
    - The source is stored on `Entry` and synced: *book* (default) or *user file*, with a date. Choosing a file sets
      *user file*; "Use the Book's Voice" in the row's menu sets it back. A chapter whose source is *user file* is
      never queued for generation automatically, on any device.
    - The audio and its origin are as in decisions 10 and 11.
    - The chosen file is local (decision 13).
    - The row shows the source, the audio's origin with the file's name when it is known, and "Choose File…" whenever
      the chapter's source is *user file* and this device has no chosen file. It never says the file is on another
      device: nothing tells whether it still exists there.
13. **A chosen file is stored apart from any job.** `ChosenAudioFile` (name to settle) is a local SwiftData model,
    never synced or backed up: entry id (unique), file id, the file's original name and its extension. The user may
    choose files for ten chapters today and press "Align" tomorrow; no job exists until then. The copy lives in
    `Application Support/AudioJobs/<file id>.<ext>`, with a new file id for every choice, so choosing another file
    never touches the copy a running job reads. It is made when the file is chosen, so a queued job does not depend on
    Files or iCloud after a relaunch. The record and its copy are deleted when an alignment of that file succeeds,
    when another file is chosen (after a job that reads the old one ends), when the source goes back to *book*, and
    with the chapter. Cancelling or failing an alignment keeps them.
14. **Install checks before replacing.** A job records at its start the chapter's text identity, its installed audio
    (`CurrentAudio`), its source with its date, the job's revision and, for alignment, the chosen file's id. Its result
    is saved only if all of them are unchanged and, for generation, the `speechInputHash` it was started for still
    matches the book's settings. Choosing a file, changing the source, cancelling or re-queueing the job raises its
    revision. Otherwise the result is discarded and the queue decides again whether the chapter still needs a job
    (decision 8). A failed job changes nothing on the entry.

### Running jobs

15. **In the background, the running job is cancelled and queued again** on iOS, before the background task
    expires; the queue resumes when the app becomes active. macOS keeps working, as today. Playback in the background
    reaching a chapter that is not ready waits and says so, as in Phase 3.
16. **A job whose voice needs a model this device lacks is *blocked*,** not failed: "Phonon is not installed", with
    the model's download row (`ModelDownloadRow`) on the audio screen. The queue moves on to other jobs and runs the
    blocked ones when the model is installed, after the check of decision 8. A voice id unknown to the installed model
    fails the job with that message.
17. **Free space is checked before a job starts and before a chosen file is copied.**
    - Generation: an estimate of the chapter's duration from its `renderedTextLength` and the speed (characters per
      second measured from existing generated chapters), times (350 MB + 29 MB) per hour, plus a margin of 50 %.
    - Alignment: the chosen file's real duration (`AVURLAsset`), with the alignment's own temporary needs, plus the
      same margin.
    - Copying a chosen file: its size plus a margin.

    Too little space fails the job, or refuses the copy, with the amount needed; the queue moves on to the next job,
    which may be shorter.
18. **Progress covers encoding.** Synthesis counts for 90 % and the M4A encoding for the last 10 %, measured by the
    time written by the encoder against the duration of the CAF.

### Audio on this device

19. **`localAudioState`** is a local field on `Entry`, never sent. Sync takes two separate decisions:

    1. **Which audio the chapter has** (`audioHash`, `fileSize`, timings, origin) is decided by the existing rules
       for entry records: the newer record wins. Nothing here changes them; a newer local record keeps its audio, and
       its peer fetches it from this device.
    2. **Whether this device fetches the file of that audio** depends only on `localAudioState`, whether the file of
       the chapter's `audioHash` is here, and that hash, never on which record is newer. A file is fetched only from a
       peer whose own record has the same `audioHash` and whose file is there, so older audio is never fetched over
       newer.

    After the merge, by the local state:

    | State | Fetched by sync | Generated ahead |
    |---|---|---|
    | no audio (`audioHash` nil) | nothing to fetch | yes, source *book* only |
    | available: the file of `audioHash` is here | no | no |
    | missing: `audioHash` set, its file not here (a newer peer record brought another hash, a restore without the file, a lost file) | yes, even when the peer's record is not newer | no |
    | evicted | never, also when the merge brings another `audioHash`; the state stays `evicted` | no |

    A device never offers audio it does not have. An evicted chapter is fetched only when the user asks on the audio
    screen, which sets it `missing` for the next sync.

    **How the fetch is signalled.** Sync only pushes: a device sends audio when its own record is newer, and the
    receiver takes only audio it expects. The device that has the file cannot tell from the records that the other
    lacks it, so the one that lacks it says so.

    - Each entry record carries `wantsAudio`, worked out when the manifest is built: the chapter has an `audioHash`
      and its state is `missing`. It is never stored, never merged and never part of the record's version, so
      setting it moves no version. `localAudioState` itself is still never sent. Freed audio (`evicted`) never sets
      it: the user's "fetch" command makes the state `missing`, and that is what sends the flag.
    - The device that lacks the file expects it: when the peer's record names the same `audioHash`, the peer's own
      record does not want the file (so the peer is not missing it too) and no update of the entry is pending, it
      registers the entry as waiting for audio. That is what lets the incoming file be accepted instead of
      discarded as unrequested.
    - The peer sends the file only when the record it merges has `wantsAudio`, names the same `audioHash`, and its
      own file is here. Otherwise it answers that the file is unavailable, so the other side stops waiting. No
      timings go with it: the records agree on `tokensHash` already.
    - On arrival the file is checked against `audioHash`, installed through `AudioLibrary.install` with the
      entry's own timings, and the state becomes `available`. Nothing else of the entry changes and no version
      moves. A file that is not that audio is discarded.
    - With three devices, two peers that have the file may both send it. This is harmless: the second one finds
      the audio installed and is not taken.
    - When the peer's newer record also changes the chapter (its timings, text or document) and names the same
      audio, the update is applied as usual and the file comes one sync later: the update does not wait for it,
      because a peer whose own audio is freed has no file to send, and an update that waited would be dropped with
      it, again at every sync.
    - A freed chapter does not fetch in an update either, also when the peer's `audioHash` changed: the record is
      applied, the state stays `evicted`, and the peer's file, which it may send as part of its own push, is not
      taken.
    - No format version is raised: before the release the manifest changes in place.

    Today `processEntryDiff` calls `stageOrApplyUpdate`, the only place that fetches audio, only when the peer's
    record is newer (`SyncEngine.swift:903`); with equal versions, or a newer local record, a missing file is never
    asked for. The second decision moves out of that branch and runs for every entry both sides have, after the
    first.
20. **Freeing audio** applies only to chapters whose origin is *generated*: audio from a user file may exist in one
    copy only. `AudioLibrary.free` announces `WillChange`, keeps the place as text (`keepPlaceAsText`, as the plan's
    "Keeping the place when audio changes" requires before audio is removed), deletes the file and sets `evicted`. It
    keeps `audioHash`, `fileSize`, the word timings and the seconds with their `lastPositionAudioHash`: they belong to
    audio that still exists, and apply again if the same file returns. It does not bump the entry version.
21. **A restore over a library keeps the local queue and chosen files.** Jobs whose chapter is gone are dropped by the
    runner; a job whose chapter got audio or another source is removed by the check before it starts (decision 8), and
    a running one fails the install check (decision 14).

### The audio screen's commands

22. **Generate selected, Generate all, Generate from here to the end** queue, as *batch*, chapters with source *book*
    that have no audio (intent *create*) or outdated audio (intent *replace*). Chapters with current audio, here or
    elsewhere, and chapters with source *user file* are skipped. When outdated chapters are included, a confirmation
    says how many existing audio files will be replaced. Missing and freed chapters with current audio are skipped;
    their rows offer fetching, and "Generate Again" (intent *regenerate*) for source *book*.

## Implementation steps

### 1. Data

- `Folder`: the book's speech settings with their date; set at import; merged in sync, carried by backup.
- `Entry`: the audio origin (replacing `importedAudio`), the chapter's source with its date, `localAudioState`.
  Origin and source travel in sync and backup; `localAudioState` does not.
- `ChosenAudioFile` (decision 13), local.
- `speechInputHash` computed in one place, from a projection identity and speech settings.
- No format version raised; the developer deletes the store (decision 9 of the plan).
- Tests: the settings and the source merge by date; the origin arrives with its audio and never without it;
  outdated is decided by the hash; a Markdown entry's generated audio gets an origin too.

### 2. One speech job at a time

- `SpeechWork` (decision 2): priorities and interruption (decision 4). Split `TTSService.generateAudio` into making
  the file (render, encode, hash, return a staged result) and installing it, so the install checks (decision 14) run
  between them; the same for alignment.
- Progress with encoding (decision 18); the space checks (decision 17); blocked jobs (decision 16).
- Both readers' commands go through `SpeechWork`; their menus stay as they are.

### 3. The queue

- `AudioJob`, the runner, one job per entry, intents, origins, priorities and revisions (decisions 1, 3, 8, 14);
  relaunch; the background (decision 15); jobs removed with their book and by Erase Library; a restore
  (decision 21).
- Tests: a relaunch keeps queued jobs and requeues a running one; Play on a queued chapter raises it without a second
  job and makes an *ahead* job *user*; leaving a chapter lowers its job, and Play on another chapter interrupts it; a
  *listen* job interrupts a *batch* one, which runs again later; a queued job of any intent is removed when the chapter's
  audio changed by sync or restore before it starts, and a *replace*, *regenerate* or *create* job when the source
  became *user file*; a failed job is retried
  only by the user and leaves the entry as it was; a result for changed text, audio, source, chosen file or settings
  is discarded.

### 4. Playback

- Play as in decision 7, also when continuous playback moves to the next chapter; the session waits and shows the
  job's progress or reason on the mini-player and in Now Playing ("Generating · 34 %"); priorities follow the waiting
  chapter (decision 3).
- Starting from a chosen place: the session keeps the shown place's text offset while it waits and seeks to its
  seconds from the new timings when the audio arrives. Today `waitForAudio` calls `noteListened`, whose
  `enterBookPlace` sets the book's reading place from the current seconds, which is the chapter's start when the
  chapter has no timings. While the session waits with a chosen offset, the reading place takes that offset instead,
  and a relaunch during the wait keeps it.
- Generating ahead and its window (decisions 5 and 6).

### 5. The book's audio screen

- Opened from the book screen. At the top, the book's voice and speed (`SpeechSettings`) and the model's download row
  when the voice needs a model this device lacks. For each primary chapter: title, duration or estimate, source,
  current audio (generated with which voice, or the file's name) and its state (none, current, outdated, missing,
  freed), the chosen file if any, and the job (queued, generating or aligning with progress, blocked or failed with
  its reason).
- Selection; the generate commands and "Generate Again" (decision 22); Cancel queued jobs; Free audio on this device
  (decision 20); fetch freed audio from a peer.
- Both platforms; the iPhone layout first.

### 6. Alignment with the user's files, and the old commands

- Each row has "Choose File…": the space check, the copy and its record (decision 13), the source becomes *user
  file*. "Align" queues every chapter with a chosen file as *batch*, intent *align*; each job runs the existing
  single-chapter alignment through `SpeechWork`.
- Nothing is matched or sorted automatically; files that do not match chapters are not supported.
- Only now, with the screen and alignment in place: remove "Generate Audio…", "Align with Audio File…" and "Realign
  with Audio File…" from the book reader; it keeps Play. The entry reader keeps them.

### 7. Freeing audio and sync

- `AudioLibrary.free` (decision 20); `localAudioState` in the manifest and the fetch decision moved out of
  `stageOrApplyUpdate` by decision 19; a restore without a chapter's file sets `missing`.
- Tests: equal versions, equal hashes, no local file → fetched; local record newer, equal hashes, no local file →
  fetched; both files here, the records' hashes differ → only the device with the older record fetches, the newer
  audio; equal versions, freed, the user asked to fetch → fetched; freed, nobody asked → not fetched, also after the
  peer's hash changes; neither side has the file → nothing offered, the chapter shows its audio as unavailable.
- Transfer of generated audio between devices: check a long chapter (a four-hour chapter is about 116 MB).

## Tests

Unit tests (Swift Testing): the queue rules (one job per entry, intents and the check before start, priorities that
follow the waiting chapter, interruption, the ahead window, relaunch, background), the install checks of decision
14, blocked jobs, chosen files kept across relaunches and cancelled alignments, the speech input hash and outdated
audio, the settings, source and origin in sync and backup, the table of decision 19 whichever record is newer,
freeing that keeps the place and the hash, the space estimates, the generate commands' choice of chapters, the order
of decision 7's rows.

On a device:

- With the app active on an iPhone, for Kokoro and Phonon: a book plays through with no wait between chapters; Play
  in a chapter without audio waits about as long as its generation, with progress, and starts at the chosen place;
  Play during a long batch job starts its own chapter at once; Play on one chapter, then on another, starts the
  second at once.
- Play in the middle of a chapter without audio, kill the app during the generation, open the book again: the
  reading place is still at the chosen place.
- The app goes to the background during generation and comes back: no crash, the queue resumes. A relaunch keeps the
  queue.
- Low space before a chapter: a clear error, nothing half-written.
- A book whose voice needs a model this device lacks: the jobs are blocked, the model downloads, they run.
- A book generated on Mac plays on iPhone with highlighting; a chapter queued on iPhone whose audio arrives from Mac
  first is not generated again.
- A book aligned chapter by chapter with the user's files plays with highlighting; files chosen, the app relaunched,
  then "Align".
- Freeing audio on iPhone, then syncs with Mac, as in [the sync scenarios](books-test-scenarios.md#sync-and-backup).
