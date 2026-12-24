# Phase 1 design: continuous playback

Status: **draft for review** (2026-12-17, revised after review). Part of [the book support plan](books-plan.md),
Phase 1. Since 2026-12-18 older libraries and peers are not supported before the release with books (plan
decision 9); the rules for older peers below describe code already built and stay as implemented.

Phase 1 makes a folder play through, entry after entry, and keeps playback alive outside the reader. It is useful
for existing folders, such as podcasts, before books exist.

## Today

- Playback belongs to the reader screen. `ReaderView` owns a `PlaybackViewModel` as a `@StateObject`; leaving the
  reader releases it, and its `deinit` pauses the player (`PlaybackViewModel.swift:78`).
- Each open reader has its own player. Several Mac windows can play at once; `liveModels` and `claimNowPlaying`
  decide which one owns the system controls.
- At the end of the audio the player seeks to zero (`PlaybackViewModel.swift:175-185`), so a finished entry looks
  unstarted.
- The position is saved only when the reader disappears or the app goes to the background
  (`ReaderView.swift:303-313`), always with the current date. A killed app loses the position since the last
  save. A paused reader that goes to the background overwrites a newer position that sync brought meanwhile.
- The reader notices new or removed audio through `.onChange` of the entry's audio identity
  (`ReaderView.swift:294`).
- Sync, deletion and generation all work in the main `ModelContext` from the SwiftUI environment.
- Folder lists sort by `sortOrder` alone (`FolderView.swift:23`); two devices can give equal values.
- System controls offer play, pause, skip ±10 s and seek (`ReaderNowPlaying.swift`). NowPlaying also has
  `MediaCommand.next` and `.previous`.
- `TTSService` publishes `generatingEntryID` while it generates an entry.
- Generation usually keeps the audio file name, replaces the file, sets new tokens and computes `audioHash` later,
  off the main actor (`TTSService.swift:460-477`). Until then the entry keeps the **old** hash, although
  `SyncEngine.stageOrApplyUpdate` expects fresh audio to have no hash yet. Generation does not reset
  `lastPosition`; only the open reader starts the new audio from the beginning.

## Decisions to review

1. **One playback session for the whole app.** It outlives the reader screen. Only one entry plays at a time, on
   iOS and on Mac. The app has one window on every platform, so one window shows the session.
2. **Playback continues after leaving the reader.** A mini-player shows the session wherever the screen is not
   the session's own entry; tapping it opens that entry's reader.
3. **The reader's player bar always belongs to the open entry.** For the session's entry it drives the session.
   For another entry it shows that entry's saved position, and Play or a word tap moves the session to it. The
   mini-player above it keeps control of what actually plays.
4. **The session never moves the screen.** When playback advances, an open reader stays where it is.
5. **`continuousPlayback` is on for every folder** (decided 2026-12-18; Phase 1 first made it off). The field is a plain `Bool`, true by default, so every folder, collection or book, plays on until the user turns it off in the folder's properties (the Edit screen of the folder), because the folder already has that screen and one toggle does not justify a toolbar button of its own. The kind of the folder does not decide it.
6. **Choosing the next entry is a pure function with a policy.** A collection skips entries without audio; a book
   waits for them and skips auxiliary chapters. Phase 1 always passes the collection policy; Phase 3 passes the
   book policy for books.
7. **`finishedAt` is history, the saved position is where to resume.** A finished entry replayed to the middle
   resumes from the middle. Playback starts from the beginning only when the saved position is at the end.
8. **The user's intent to play is kept apart from the audio being ready** (`playWhenReady`). Audio that becomes
   ready never starts playback the user has paused.
9. **New synced fields are dated fields:** a value plus its own update date, merged by that date on every sync,
   independent of the record version. This is the Phase 1 rule for new fields through an older peer. Later
   phases add no rules for older peers.
10. **One order for every list and for playback:** `sortOrder`, then `createdAt`, then `id`.

## Architecture

### `PlaybackSession`

A new `@MainActor @Observable` object, one per app, created in `KoroApp`, using the main `ModelContext`, and
passed through the environment. It takes over what `PlaybackViewModel` does with the player:

- the `AVPlayer`, its time and end observers, rate and seeking;
- the audio session token and interruption handling (iOS), in `PlaybackAudioSession`;
- the `MediaSession` and `ReaderNowPlaying`, held by its `NowPlayingPublisher`, so the system controls follow the session,
  not a screen;
- saving the position;
- choosing the next entry; `NextChapterPreparation` prepares its audio, and the result is used only if the session still
  wants that chapter with that audio.

The session is the only owner of the state and the position. Live speech, the reading place and the moves between chapters
stay in it: all of them change that state, so taking them out only to make the class smaller would add ties.

It keeps the entry's `id` and resolves the model through the main context. With one session, the Now Playing
claim queue, `liveModels` and `reassignNowPlaying` go away. The session claims Now Playing when playback starts and
withdraws it when it becomes idle.

### Installing audio

The audio can change without the file name changing (regeneration), so the name is no signal that it was replaced.

Instead, one function installs audio for every source — generation, sync, backup restore, alignment and ZIP
import — and `AudioLibrary` is the only place that replaces an entry's audio file or removes it from a living
entry (a text edit or sync; deleting the entry removes its file separately). Installing:

- checks the word timings and refuses audio without usable ones, with nothing changed (below);
- replaces the file and sets the tokens;
- sets `audioHash` and `fileSize` of the new file. The caller knows the hash before installing: a manifest with
  audio but no hash makes a new peer take the entry without its audio and never ask again;
- applies the position the caller chooses (below);
- increments the entry's install revision, then posts an "audio installed" or "audio removed" event with the
  entry's id, after the position is final and, for a caller that rolls back on failure, after its save.

The position follows "Position and progress" in [the plan](books-plan.md#position-and-progress). Before it replaces
the file, installing derives `textOffset` from the seconds and the old timings, while both are still there, if the seconds belong to the old audio and `textOffset` is older or absent. After the caller's changes it settles the
seconds for the new audio as the plan's table says, and stores their hash with them. The position keeps the date of
the user's action: replacing audio is not progress through the text, so nothing is dated "now".

| Source | Position |
|---|---|
| Regeneration, alignment | carried over through `textOffset` |
| Sync replaces existing audio | the newer of the local position, carried over, and the sender's |
| Sync inserts a new entry | the sender's positions, hash and dates |
| Restore replaces audio | the newer of the local position, carried over, and the backup's |
| Any source installs identical audio (by stored hash), such as realignment or restore | seconds unchanged; the merge by date applies |

If the rendered text changed, the old text position is cleared first, and only then is a position for the new text
applied. Removing audio derives `textOffset` first, then clears the seconds.

The revision covers work that reads an entry's current audio: its result applies only if the revision is still the
one it started with. Every source stores the hash together with the audio, so nothing fills it in later. Revisions are
in memory, per entry id, so they cover entries that are not playing.

### Audio always has timings

Decided 2026-12-22. Audio on this device, generated or from a file, has word timings that name exactly that audio and
the entry's current text, and place at least one word in it. Every text place then has its second, so playback has one
set of rules and no branch for untimed audio. Nothing repairs a broken state; each source prevents it:

| Source | How the rule is kept |
|---|---|
| Generation | The result is refused when the text or the audio changed meanwhile, in the queue and for a single entry. Speech without a word, such as of symbols alone, is an error. |
| A file of the user | An entry gets the audio only from a finished alignment. |
| ZIP | The manifest names the audio and the timings by their hashes, and the text of the timings. An archive whose audio, text or timings do not fit is refused and adds nothing; the message offers a new entry from the audio file and the text. An archive of text alone is taken. |
| Text edit (`AudioLibrary.changeText`) | Generated audio is deleted: it speaks the old text and can be made again. A recording stays with the timings of the words that are left. When none are left, the editor asks: cancel, or save and delete the recording. The same holds when the file is only on another device. |
| Sync | Text, audio and timings are applied together, after the bytes are checked against the peer's record and the timings against the text. What does not fit is left for the next sync. Timings take a new identity only together with the text it names. |
| Restore | A backup whose audio has no fitting timings is refused whole. Generated audio the backup does not have goes with the text it spoke; a recording follows the rule below. |

**A recording is never deleted without consent.** Its file can exist in one copy, on another device than the one that
edits, and that device may never have known it. So a peer's or a backup's copy of the entry, with other audio or with
none, passes one check (`AudioLibrary.fateOfRecording`):

| The other copy | The recording here |
|---|---|
| The user deleted or replaced this recording there | Gives way. |
| Has no audio, or generated speech | Stays with the other copy's text and the timings of the words that are left. The speech is not taken; after a sync the recording replaces it on the peer. |
| Has another recording, or a text with none of the words | The entry is left as it is; so is the peer. Both devices keep what they have until the user edits or replaces one of them. |

`Entry.deletedRecordings` lists the recordings the user deleted or replaced, by hash and once for each time. It syncs and
is backed up. Only a deletion the entry here does not know of yet counts, so an old one never deletes the same file
added again later.

Before the first word, after the last one, and at words the recording does not have, Play starts at the nearest
following spoken word, else at the last one. A chapter without a file here has only its text place: it is spoken from
there, waits, or its file is on another device. Speech made on the fly can have a group without words; only the
highlight pauses there.

### Noticing changes

The session cannot rely on the reader's `.onChange`, because no reader may be open. It watches:

| Change | How it is noticed | Result |
|---|---|---|
| The entry is deleted (UI, sync, folder deletion) | after each save of the main context, the entry no longer resolves or `isDeleted` | stop; idle |
| Audio installed (generation, sync, restore) | the "audio installed" event | load the new audio at the position installed with it; keep `playWhenReady` |
| Audio removed (text edit, sync) | the "audio removed" event | failed: "audio removed" |
| Tokens changed, same audio (sync of timings only) | Observation on the entry's `tokens` | reload tokens only; playback continues |
| Audio appears for the entry the session waits for | the "audio installed" event for that entry | preparing; plays only if `playWhenReady` |
| Generation of the awaited entry fails | `TTSService` ends without audio for it | failed, with the reason |

Readers no longer compare the audio identity: they follow the session and only watch the entry's `tokens`.

### Load generations

Every change of the loaded entry or audio increments a load generation. Asynchronous work — preparing an item,
observers, the end notification of an `AVPlayerItem` — carries the generation it started with and is ignored when
it no longer matches. Pressing Play on A, B and C quickly ends with C loaded; a late "ready" or "ended" from A or
B changes nothing.

### What stays in the reader

`PlaybackViewModel` becomes the reader's view state:

- the decoded word tokens and the active range;
- for the session's entry: the session's time, turned into a highlight;
- for another entry: the highlight at the entry's saved position, with no player.

Play or a word tap in a reader of another entry calls `session.play(entryID:at:)`. A skip or a jump to a note
there only moves where that Play starts. Opening a reader does not take the session from an entry the user has
played, even a paused one, so the system controls stay with it.

### Mini-player

A bar shown when the session is not idle and the screen does not show the session's entry: in `LibraryView`,
`FolderView` and in the reader of another entry, on iOS and Mac. It shows cover, entry title, folder name,
play/pause and the waiting or failed state. Tapping it opens the session's entry.

After a relaunch the session is idle, but the mini-player shows the last played entry, paused. This comes from a
local `UserDefaults` key holding the last session's entry. It stays after Phase 3: the synced `lastEntryID` of a
book says where that book resumes, while the local key says which book or collection was playing last.
When the held entry cannot be read, the session stops, but the entry stays the last played one: a failed read is not a
deletion.

## Session state

The session has a state and, separately, `playWhenReady`: whether the user wants audio to play. Play sets it;
Pause, unplugged headphones, errors and becoming idle or finished clear it. An interruption pauses the player and
`PlaybackAudioSession` remembers to resume if `playWhenReady` was set; Pause during the interruption clears both, so
the system's later resumption recommendation is ignored.

| State | Meaning |
|---|---|
| idle | nothing loaded |
| preparing | loading an entry's audio |
| ready | audio loaded; plays when `playWhenReady` is set, otherwise paused |
| waiting | a book's entry to play has no audio yet |
| failed | the audio is missing, removed or cannot play, or its generation failed |
| finished | the last entry ended, or an entry ended with continuous playback off |

Transitions:

| From | Event | To |
|---|---|---|
| any | play another entry (reader, mini-player, next, previous) | preparing, new load generation |
| any | the entry is deleted | idle |
| any | the user closes the mini-player | idle, with the position saved |
| finished | Play on the same entry | preparing, from the beginning |
| failed | Play or retry | preparing |
| preparing | audio loaded | ready |
| preparing | file missing or unplayable | failed |
| preparing | the user cancels | idle |
| ready | Play / Pause | ready, with `playWhenReady` set or cleared |
| ready | audio removed | failed |
| ready | audio replaced | preparing, `playWhenReady` kept |
| ready | natural end | see "End of an entry" |
| waiting | audio appears | preparing, `playWhenReady` kept |
| waiting | generation fails | failed |

Pausing while waiting is allowed: it clears `playWhenReady`, so the audio is loaded paused when it arrives.

## Rules

### Next entry

One function decides, given the folder's entries in the shared order, the current entry, a direction and a policy:

- **collection:** the nearest entry with playable audio in that direction; skip the rest. An entry whose file
  exists but fails while preparing is skipped too, by automatic advance and by next and previous, and the
  mini-player notes it. If nothing playable is left in that direction, next and previous put the session back on
  the entry they started from, at the same place and playing or paused as before. Only an explicit Play of that
  entry (from its reader) shows the failure;
- **book:** the adjacent entry that is primary; entries of auxiliary chapters (`isPrimary == false`, EPUB
  `linear="no"`) are skipped in both directions, by automatic advance and by next and previous. Choosing one in the
  chapter list still plays it, and then advance continues from it. If the chosen entry has no audio, the session
  waits for it. If every remaining entry in that direction is auxiliary, that is the end of the folder.

No next entry means the end of the folder. The order is read at the moment of the decision; no queue is kept.

### End of an entry

1. Set `finishedAt` (with `finishedUpdatedAt`) and save the position as the audio's duration.
2. If `continuousPlayback` is off, become finished.
3. Otherwise move to the next entry with `playWhenReady` unchanged. No next entry: finished.

### Manual moves

| Action | Sets `finishedAt` | Next entry's playback |
|---|---|---|
| Natural end | yes | follows `playWhenReady` |
| Next while playing | no | plays |
| Next while paused | no | loaded paused |
| Previous | no | as before the press |
| Another entry from a reader | no | plays |

- Previous always goes to the previous entry in the shared order (collection policy: entries without audio are
  skipped), from that entry's saved position; in a book, from the chapter's beginning (below). It never restarts the current entry: the position of the current one
  is saved when the session moves, and a press, or three presses on headphones, in the middle of a long chapter
  must not lose the place. Koro plays information, not music, where restarting a track only gets in the way.
- **Book chapters** (decided 2026-12-21, replacing the earlier rule that Next and Previous open a chapter at its
  saved place): every move opens the chapter at its beginning, whatever place it had, and the old place is
  replaced. This holds for an automatic advance, Next, Previous and a contents item; only "Resume" opens at the
  saved place. It is the same for a file, a stream, a prepared buffer and a chapter that waits for its audio, and a
  prepared buffer is used when there is one. A collection is unchanged: saved positions, no questions.
- **Reader controls.** The continuous reader and Markdown chapters share `PlayerBar`. Previous and Next move
  the session. Each is enabled when the session holds the displayed chapter and has a neighbour in that direction,
  including while waiting for audio. The slider and timed skips stay disabled until there is an audio source.
  The slider seeks by elapsed time for a file with known duration and by text position for streamed speech.
  Tap the right timer to switch between total and remaining time.
- **Confirmation of Next and Previous in a book.** At 1% or more of the current chapter (boundary included),
  `requestMove` sets `pendingMove` and `confirmsChapterMove` asks whether to leave. Below 1% the session moves
  immediately. Collections never ask. Files use elapsed time divided by duration. Streams use the spoken offset
  divided by text length. While waiting for audio, progress and Resume use the chosen offset (including zero)
  or, if none was chosen, the chapter's saved text offset. Declining leaves the chapter, position and playback
  state unchanged.
  Confirming opens the chapter at its beginning. Nothing is asked when there is no chapter to go to. A question
  is withdrawn when the session loads another chapter (an automatic advance included), stops, or the screen shows
  another chapter or goes away; a late "yes" then does nothing. An automatic advance never asks. The system
  controls (lock screen, headphones) have no place for a question: they move at once, to the chapter's beginning
  (current behaviour, kept on purpose; the exception is not extended to the screen buttons).
- **The beginning of the audio is 0:00**, including a pause before the first word. For book chapters,
  `ReadingPosition.resumeTime(of:in:includeLeadIn:)` gives 0 for text offset 0, and `settle` after an install, `start`
  and the arrival of a file for a waited chapter use it. A word the user chose is still `time(of:)`: tapping the
  first word starts at that word. Seconds that were really saved, also inside the first word, are kept when they
  belong to the audio. Collections keep the timing of the first word for text offset 0.
- **Contents.** A contents item opens its chapter at the start, also when it names an anchor
  (`ChapterOpening.fromContents`); the reader's preview of that chapter is loaded at 0:00, and Play, which plays
  from the place the reader shows, starts at 0:00 for a file, a stream or a chapter
  waiting for its audio. In a Markdown chapter without audio, scrolling before Play replaces the opening
  position with the visible text offset, even before the delayed reading-place save.
  A skip or seek before Play takes precedence over the opening position. The keyboard and the
  player button use the same Play action. When another chapter is playing, the preview and relative skips
  still start at zero.
  Starting playback outside the reader clears the preview, so a later pause shows the listening position. All of this holds for a paused
  stream too: its progress shows 0% and a skip counts from the start of the chapter.
- Next and previous work whether or not `continuousPlayback` is on; it only decides what happens at a natural end.
- Next on the last entry and previous on the first do nothing; their buttons are disabled, in the reader and in
  the system controls.

### Where an entry starts

- From the saved position, resolved as in "Position and progress". The seconds may belong to other audio, after a
  sync for example, so they are used only when `lastPositionAudioHash` matches the entry's audio. Otherwise the
  start is found from `textOffset` through the word timings.
- From the beginning when there is no position, or it is within 0.5 seconds of the end (the position a natural end
  saves, with rounding).
- `finishedAt` does not change where playback starts.
- Exception, a book: a chapter that playback reaches by itself, by Next or Previous, or from the contents, starts at
  its beginning, whether it is a file, a stream, a prepared buffer or a wait for audio. The chapter's earlier saved
  place is replaced by the start. Only "Resume" starts at the saved place. See "Manual moves".

### Saving the position

The session saves `lastPosition`, `lastPositionUpdatedAt` and `lastPositionAudioHash`. With them it
saves `textOffset` and `textOffsetUpdatedAt`, with the same date. It saves:

- every 15 seconds of wall time while playing;
- on pause, seek, entry change, end, before the entry's audio is replaced or removed, and when the app goes to the
  background.

A save writes only when the position changed since the session's last save or load. A paused session that goes to
the background therefore keeps a newer synced position. Saves of a superseded load generation are dropped, so a
late save from the previous audio cannot land on new audio.

At the fastest speed, 1.75×, a killed app can lose up to about 26 seconds of audio; tests use that bound.

### Positions arriving by sync

- **Playing entry:** the player ignores them; its next save wins.
- **Loaded, not playing** (`ready` without `playWhenReady`): a newer synced position moves the player there,
  without starting it.
- **Not loaded:** nothing to do; the entry starts from the synced position later.

The reader no longer saves positions itself. A save never bumps the entry version, as today.

### System controls

`.next` and `.previous` are offered alongside skip and seek. Which buttons the Lock Screen shows when both skip
and next/previous are offered must be checked on device; headphone and car controls use next/previous.

### Events during playback

| Event | Result |
|---|---|
| The user opens another entry or folder | Nothing. Playback continues. |
| Entries are reordered or moved to another folder | Nothing now; the next entry is chosen at the end, by the current order. |
| Phone call, Siri, other interruption | As now: pause; resume when the system recommends it and the user had been playing. |
| Headphones disconnected | Pause and clear `playWhenReady` (verify the system's behavior on device). |

## Data model

| Model | Field | Meaning |
|---|---|---|
| `Folder` | `continuousPlayback: Bool` | true by default; the user turns it off |
| `Folder` | `continuousPlaybackUpdatedAt: Date?` | when the user last changed it |
| `Entry` | `finishedAt: Date?` | when the entry was last finished; nil means not finished |
| `Entry` | `finishedUpdatedAt: Date?` | when `finishedAt` was last set or cleared |
| `Entry` | `textOffset: Int?` | UTF-16 offset of the position in the main-flow projection (the rendered body of a Markdown entry) |
| `Entry` | `textOffsetUpdatedAt: Date?` | when the user set it |
| `Entry` | `lastPositionAudioHash: String?` | the audio `lastPosition` was measured in |

All optional, so the SwiftData migration is lightweight. Clearing `finishedAt` is an explicit action ("Mark as
unfinished") that sets `finishedUpdatedAt`. Finished entries show a check mark in the folder list.

## Sync and backup

### Dated fields

`FolderRecord` and `EntryRecord` gain the fields above, all optional. On every sync, for every pair of matching
records, whatever their versions:

- a remote date newer than the local one: take the remote value, including nil (a cleared value);
- a missing remote date (an older peer, or never set): keep the local value;
- an inserted record copies the values and dates.

`textOffset` is a dated field with one more condition: it applies only when the record's `bodyHash` matches the
local one. From Phase 3 both content kinds compare the text identity instead, projection version and
`renderedTextHash` (see [the data model](books-data-model.md#text-identity)). When the body arrives with the same sync, it is applied after the body.

`lastPosition`, its date and its hash merge as one value. They are sent only when the hash equals the record's
`audioHash`. A backup follows the same rule, so its `audioHash` key already names the audio of the seconds, and it
has no `lastPositionAudioHash`. It saves `bodyHash` with `textOffset`; from Phase 3 it saves the text identity
instead ([backup of document entries](books-data-model.md#backup-of-document-entries)).

Seconds for a different file stay in the pending sync record until installation. If the file never arrives,
local seconds remain usable. A matching text position can merge immediately. When sync or restore installs
another file, discard the old file's seconds before comparing dates. Only the transferable text position
can compete with the incoming file's seconds.

Dated fields never bump `version`, as `lastPosition` does not. Older peers decode manifests with unknown keys and
drop them; they never send a date, so they never overwrite these fields.

A device that receives a folder through an older peer gets it without the fields, but the next sync with any newer
peer fills them in, even at equal versions. Phase 3 does not extend this rule: peers with another protocol version
are refused, and immutable book content (documents, resources, contents) travels by hash; see
[the data model](books-data-model.md#sync-categories).

### Backup

The backup item gets the same keys. Restore merges them by date, as it now merges positions.

### Order

`sortOrder`, `createdAt`, `id` becomes one shared comparator, used by `FolderView`, the next-entry function and,
later, the book screen. It changes no stored data.

## Mac

- One window: the app's scene is a `Window`, not a `WindowGroup`, so there is no New Window and no window tabs.
  Closing it quits the app, which saves the position first. On iPad `Info.plist` turns off multiple scenes.
- The mini-player appears wherever the screen is not the session's entry, as on iOS.
- The menu bar Now Playing follows the session.

## Implementation steps

Each step builds, passes tests and keeps the app usable.

1. **Fields, order, sync and backup.** The four fields, the shared order, manifest keys and dated merge in
   `SyncEngine` and `BackupManager`, with tests. No playback change.
   Done 2026-12-17. Migration of a real library is no longer required (plan decision 9).
2. **`PlaybackSession` without new behavior.** The single audio installation function first, used by
   generation, sync and restore. Then move the player, audio session and Now Playing out of `PlaybackViewModel`,
   with load generations, change observation and `playWhenReady`. Leaving the reader still
   pauses, so the change is a refactor. Remove the multi-reader Now Playing code.
   Done 2026-12-17; seeking, highlighting, interruptions and Lock Screen controls checked on an iPhone.
3. **Position model.** The three position fields, their sync and backup, one shared conversion between seconds and
   `textOffset`, and carrying the position over in audio installation and removal. This replaces the position
   clearing in generation, alignment and sync.
   Done 2026-12-17: the rules are in `ReadingPosition`; unit tests and a migration of a library written by `main`'s
   models pass. Regeneration and realignment checked on an iPhone. A copy of a real library and sync with a build
   of `main` are no longer required (plan decision 9).
4. **Playback outlives the reader.** Mini-player, resume after relaunch, position saving rules. Every save decodes
   the entry's word timings; cache them before saving periodically.
   Built 2026-12-18; unit tests pass on Mac and the iOS build succeeds. Checked on Mac (Release build, real
   library, 2026-12-18): the mini-player after Play and its absence for a previewed entry, reading another entry
   while one plays, `kill -9` at 1× (4–6 s lost) and 1.75× (6 s of audio), Quit and closing the window (0–1 s),
   pause and seek saved at once, one window, word taps and highlighting. Not checked: the failed state and its
   close button (needs the audio file renamed). Checked on an iPhone (2026-12-18): playback and saving with the
   screen locked, a kill from the app switcher while playing in the background, the mini-player after Play.
   Decisions taken:
   - The mini-player shows only an entry the user played (or the one restored after a relaunch), never one a reader
     merely previewed. A previewed entry goes with its reader.
   - At a natural end the session still resets to zero and saves that, as before, until step 5 records `finishedAt`
     and the duration.
   - A sync arriving while the session is playing is ignored; a paused one moves when the main context saves a
     position with a newer date than the one the session last read or wrote. Pausing a playing session writes its
     position even if it hardly moved, when another one arrived meanwhile.
   - Every save of the position also saves the main context, so autosave is not relied on.
   - After a relaunch the restored entry does not claim Now Playing until the first Play in the app, so the Lock
     Screen and headphone buttons do not start it. Without an audio file the session waits, paused, at the place read to; an
     entry that nothing can speak leaves it idle and the key stays, as the file may arrive by sync.
   - One window on every platform (2026-12-18): a `Window` scene on Mac, which quits when closed and saves the
     position on quitting, and no multiple scenes on iPad.
5. **Continuous playback.** The next-entry function, end-of-entry rules, `finishedAt`, the folder toggle, check
   marks, "Mark as unfinished".
   Built 2026-12-18; unit tests pass on Mac and the iOS build succeeds. Not yet checked on a device (see the
   lists below). What was built:
   - `NextEntry.choose` (`NextEntry.swift`) is a pure function over small `PlaybackCandidate` values (id, order
     fields, `hasAudio`, `isPrimary`) and a policy. It sorts them with the shared comparator, `inLibraryOrder`,
     which `FolderView` uses too. The session always passes `.collection`; the `book` policy is covered by tests
     of the function only, because `Entry` has no `isPrimary` yet.
   - A natural end sets `finishedAt` and `finishedUpdatedAt` to one date through `mergeFinished`, and saves the
     position as the audio's duration (so `textOffset` is the end of the text) in one save. Then the session is
     `finished`, or, with `continuousPlayback` on, loads the next entry with `playWhenReady` unchanged.
   - Decisions taken:
     - `waiting` is not added to the state machine. The collection policy skips entries without audio, so
       nothing in Phase 1 can wait; Phase 3 adds the state with the book policy.
     - `finished` behaves like a paused session that has ended: Now Playing stays published, paused, so Play on
       the Lock Screen starts the entry again. The mini-player shows "Finished" and a close button, as for
       `failed`; closing forgets the last entry, so a relaunch does not bring it back.
     - Play on a finished entry starts from the beginning and does not clear `finishedAt`. A seek or a word tap
       in a finished entry makes it `ready` at that place; the saved position is the end until then.
     - A saved position within 0.5 seconds of the end starts over. Text positions already did, through
       `textOffset`; for seconds the session checks it when the duration is known, and the position that was
       read this way is not written back.
     - An automatic advance that meets audio that does not load skips that entry, remembers it for the rest of
       that advance, and shows "Skipped “…”" in the mini-player until the user plays something or the next
       advance starts. If nothing playable follows, the session goes back to the last entry that played: it is
       `finished` there, paused at its end, the last-entry key points to it, and the note stays. A manual play
       of an entry that does not load still ends in `failed`.
     - The toggle is only in the folder's properties (Edit), saved with Save like the other properties; there is no toolbar button for it, so a single toggle does not need a menu of its own. A folder without a value is off. The user's
       changes (the toggle, "Mark as Unfinished" and the end of an entry) are dated `max(now, stored + 1 ms)`,
       so a clock behind a peer's last change does not make them vanish.
     - The reader shows no finished mark; only the folder list does.
     - The open reader never moves. After an advance it keeps its entry, shows that entry's saved position, and
       the mini-player shows the new one.
   - Not checked: everything on a device. In unit tests the end is signalled by posting the item's end
     notification, so the real end of the audio, the hand-over between two items while the screen is locked and
     the player's state on that edge are untested.
6. **Previous and next** in the app and in system controls.
   Built 2026-12-18; unit tests pass on Mac and the iOS build succeeds. Checked on Mac together with step 5
   (Release build, real library, 2026-12-18): advance with the open reader staying put and check marks, Finished
   with continuous playback off and at the last entry, a finished entry resuming from the middle, "Mark as
   Unfinished", Next in the reader moving the reader without growing the stack, Previous keeping the place, the
   edges of the folder, Next and Previous setting no check mark, and the player bar at the narrowest window. Not
   checked on Mac: a damaged entry, the system's Now Playing controls and media keys, truly rapid presses. Checked on an
   iPhone (2026-12-18): a folder plays through with the screen locked when continuous playback is on in the
   folder's properties; headphone double and triple presses move between entries and keep the place; the
   redesigned player bar fits. The Lock Screen shows the skip buttons, not next and previous, when both are
   offered, so its Next and Previous and their enabled state cannot be checked there. Not checked on a device: an
   entry whose audio does not load (unit tests cover it). What was built:
   - `PlaybackSession.next()` and `previous()` follow "Manual moves". The target comes from `NextEntry.choose` with
     the direction and the collection policy, over the same candidates as an automatic advance (so entries without
     audio are skipped both ways). An entry that does not load is passed over too, in the same direction, with the
     "Skipped" note (`ManualMove`, as `advanceOrigin` for the end of an entry); with nothing playable left the
     session returns to the entry the press started from, at its place and in its state (`returnToOrigin`, not
     `finished`). Otherwise the failure would drop the audio session and the system controls, which on a locked
     phone cannot be brought back. Only `play(id)` of that entry fails. A move keeps `playWhenReady` (`load(_:keepingPlayback: true)`), so Next
     plays while playing and loads paused on a pause or after the end; Previous keeps the state it found. Neither
     sets `finishedAt`, and neither looks at `continuousPlayback`. The target is chosen from the entry the session
     holds at that moment, so quick presses move one entry each; a late end notification of an earlier item is
     dropped by the load generation.
   - `previous()` always goes to the previous entry; there is no 3-second rule and no restart of the current entry.
   - `hasNeighbour(_:)` says whether Next or Previous has a target. The reader's player bar has Previous and Next
     buttons around the skip buttons; they are disabled when the reader's entry is not the session's, and at the
     ends of the folder. The mini-player has none.
   - `ReaderNowPlaying.commands` has `.next` and `.previous` after the skip commands, marked with `.enabled(_:)`
     from `canGoNext` and `canGoPrevious` (see below for when they are refreshed).
   - Previous and Next in the reader's player bar move the reader with the session. `ReaderView` is now a thin
     wrapper that holds the shown entry in `@State` and draws `ReaderScreen` (the old reader) with `.id(entry.id)`,
     so the navigation stack does not grow and the screen state starts afresh for the new entry. The wrapper
     follows the session only while a move from the bar is loading, so it also follows past a skipped entry or
     back to the origin; afterwards it stays put. The rule "the session never moves the screen" holds for automatic
     advance and for Next and Previous from the Lock Screen and headphones. The old reader's release calls
     `readerClosed`, which leaves an entry the user played; the new one registers with `readerOpened`. Logic is
     unit-tested; the navigation itself is not checked in the UI.
   - From the step 5 review: a seek (including a skip) of an entry that is still loading after the session went
     back to the end of the last entry that played clears `restingFinished`, so the entry no longer turns
     `finished` when it is ready. `dateOfChange(_:after:)` is a free function in `Models.swift`, used by `Folder`
     and `Entry`.
   - Decisions taken:
     - Previous never restarts the current entry (user decision at review). A restart would save position 0
       through `seek(to:)` and erase the place in a long chapter on an accidental press, such as a triple press on
       AirPods; the app is for information, not music. So Previous on the first entry does nothing and is
       disabled, and `canGoPrevious` is `hasNeighbour(.backward)`.
     - The player bar's side items are 64 pt wide instead of 76 pt to make room for the buttons.
     - The mini-player has no Previous and Next, decided at review. The reader of another entry has them
       disabled.
     - `canGoNext` and `canGoPrevious` are recomputed (`refreshCommandAvailability`) at every Now Playing update, after every save of
       the main context and on every audio change of any entry, so audio arriving for the next entry, or its
       deletion or reordering, changes the system's Next at once, without a pause or Play.
   - Not checked on a device, besides the rest: Next on the Lock Screen onto a damaged entry skips it; Next in the
     reader moves the reader to the new entry; and Previous and Next on the Lock Screen become enabled when an entry
     with audio appears after or before the playing one, without Pause.
   - Not checked: everything on a device, and the player bar's layout on a narrow iPhone. Which buttons the Lock
     Screen shows when skip and next/previous are both offered, whether `.enabled(false)` greys or hides a button,
     and the headphone and car buttons are known only from the API.

## Tests

Unit tests (Swift Testing):

- Next entry: order with equal `sortOrder`, skipping in collections, waiting in books, skipping auxiliary chapters
  in books, first and last entry, reorder during playback.
- State: every transition in the table; Play on A, B, C in quick succession ends with C; a late end notification
  of a previous item is ignored; audio arriving while paused does not start playback.
- Start position: a replayed finished entry resumes from the middle; a position at the end starts over.
- Position saving: an unchanged position is not saved; a paused session keeps a newer synced position; a save from
  a superseded load is dropped.
- Dated merge: newer, older, missing date, cleared value, equal versions through an older peer (A → B → C, then
  C syncs with A).
- Position: each row of the resolution table; equal dates with matching and other audio; seconds to text and back
  across different word splits, with emoji and Markdown; the end of the audio; a changed rendered text; a remote
  position for other audio or other text.
- Installing audio: each source sets the position from the table, whether or not the entry plays; regeneration
  under the same file name reloads the player.
- Backup round trip and restore over newer and older values.

On a physical iPhone:

- A folder with continuous playback on plays through with the screen locked, entry after entry, and the Lock
  Screen follows each one (title, cover, position). With it off, the first entry ends and playback stops.
- Kill the app during playback at 1× and 1.75×; relaunch: at most 15 seconds of wall time lost.
- Interruptions: call, Siri, headphones disconnected; no playback starts by itself afterwards unless the system
  recommends resuming.
- Lock Screen and headphone controls, including next and previous.
- Reading another entry while one plays: the reader does not move; the mini-player pauses the playing entry.

On Mac: closing the window or quitting during playback keeps the position; relaunching shows the entry paused.
