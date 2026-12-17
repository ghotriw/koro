# Book support test scenarios

Detailed checks for [books-plan.md](books-plan.md). Add a scenario when a bug or a real book reveals a new case.

Phase 0 measurements have no pass thresholds. Speech and reader checks from Phase 4 on use the targets Phase 0 sets.

## Control books

Keep a list of real books used for checks (not committed): short and long fiction, one with nested contents, one technical, one without contents, one with a single huge chapter, one with 200–300 chapters.

## Migration and compatibility

Required:

- Migrate a copy of a real library: current release → Phase 1, Phase 1 → Phase 3, and current release → Phase 3 directly. Entries, notes, positions and audio are unchanged.
- An older version of the app receives a book by sync and by backup restore: every chapter opens as readable text.
- An older peer edits a book: book fields survive.
- An older peer reorders or removes chapters: the chapter list still works.
- A (new) → B (old) → C (new), then C syncs with A: the book is fully restored on C. The same for `continuousPlayback` and `finishedAt` on a plain folder.
- A cleared value (author, progress, `finishedAt`) stays cleared after sync.

## Import

Required:

- No text lost or duplicated compared with the spine.
- Chapter order and titles; preface, dedication and afterword present.
- Markdown-like characters in the book (`*`, `_`, `[`, `` ` ``, `\`) appear as written and are not formatted.
- UTF-16 ranges stay correct with emoji, surrogate pairs, combining characters and right-to-left text.
- An archive with paths that leave the extraction folder is refused. An archive that unpacks beyond the size limit is refused.
- Cancel, write error and low space leave no partial book.
- A DRM book is refused with a reason; a book with only encrypted fonts imports.

Desirable:

- Import time and peak memory.

## Library

Required:

- Deleting a book removes its entries, notes, audio and source file.
- Notes in a book chapter survive relaunch, sync and backup restore.
- A book with 200–300 chapters, some of them with audio (for example *Les Misérables*): book screen, chapter list and progress open quickly, and a sync with no changes finishes quickly.

Desirable:

- Turn a folder into a book and back: entries, order, positions and audio are unchanged.

## Reader and position

Required:

- Position restored after killing the app, with audio, without audio, after deleting and regenerating audio, and after changing voice or speed.
- Reopening or rewinding a finished chapter keeps it finished.
- Listen to one chapter, read another, let playback advance, kill the app: "Resume" opens the playing chapter.
- Different audio for the same chapter on two devices: the place carries over by text, not by seconds.
- An older peer listens further in a chapter with the same audio: the new device opens at the newer place.
- An older peer listens further with different audio: the new device keeps its text position and does not jump to the seconds.
- A position derived during sync does not beat a newer position from a third device.
- Regenerate on Mac, then listen on iPhone before its next sync: after the sync, iPhone stays at the place listened last.
- A sync brings a newer text position for new audio that does not arrive. With matching text and local word timings, the old audio plays from that text position.
- The local entry wins the sync and its audio has no word timings. A peer sends newer seconds for different audio without a usable text position. Playback resumes at the exact local seconds.
- Listen after local word timings become unavailable, then replace the audio by sync or restore. The incoming seconds for the replacement are newer than the saved text position but older than the last local listen. Playback resumes at the incoming seconds and keeps their date.
- Edit the visible text on one device: a peer's older position in the previous text is not applied.
- Sync with a build from `main` in both directions after regeneration: once the new audio arrives, it has no position in wrong seconds, and this version keeps its place.
- Seconds for new audio arrive before the file, then the file installs: playback resumes at those exact seconds.
- New text and a position in it arrive in one sync: the old position is cleared and the new one stays.
- Realigning the same audio file keeps the exact seconds, even if the words are split differently.
- Regenerating during playback keeps the place the player had reached.
- Several voice changes in a row without listening do not move the text position.
- A change of Markdown formatting alone keeps the position.
- Mismatched structure, stale timings or damaged contents: the chapter still opens.

Desirable:

- Time to open the longest chapter; scrolling stays smooth.
- The same checks in the macOS reader.

## Playback

Required:

- Chapter transition on a locked iPhone when the next chapter's audio exists.
- Next chapter still generating, failed, or missing: playback waits and says so; a book never skips silently.
- Opening another chapter or book during playback.
- Audio removed or chapters reordered during playback.
- Last chapter ends.

Desirable:

- Previous and next from the lock screen and Control Center.
- Phone call or other interruption during playback; headphones disconnected.

## Speech and storage

- Generation speed against playback speed, on a physical iPhone, with the app active (baseline: about 27× on iPhone 14 Pro).
- The app goes to the background during generation: no crash, and the queue resumes on return.
- Queue resumes after a relaunch or interruption.
- Temporary space during generation.
- Low space during generation.

## Sync and backup

Required:

- Two devices, both reading the same book.
- Generate on Mac, listen on iPhone.
- Free audio on iPhone, then sync: Mac keeps its audio and iPhone does not fetch it again.
- Free audio on iPhone, then rename the entry on Mac so its version changes: iPhone does not fetch the audio, Mac does not lose it.
- Free audio on iPhone, then a third device that has no audio syncs only with iPhone: it shows the audio as unavailable and does not wait for it.
- Restore a backup over a newer and an older library.
- Restore a backup made without generated audio: chapters open as text, audio shows as missing and can be fetched or generated.
