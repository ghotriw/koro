# Book support test scenarios

Detailed checks for [books-plan.md](books-plan.md). Add a scenario when a bug or a real book reveals a new case.

## Control books

Keep a list of real books used for checks (not committed): short and long fiction, one with nested contents, one technical, one without contents, one with a single huge chapter.

## Import

- No text lost or duplicated compared with the spine.
- Chapter order and titles; preface, dedication and afterword present.
- Cancel, write error and low space leave no partial book.
- DRM book is refused with a reason; a book with only encrypted fonts imports.
- Import time and peak memory.

## Reader and position

- Time to open the longest chapter; scrolling stays smooth.
- Position restored after killing the app, with audio, without audio, after deleting and regenerating audio, and after changing voice or speed.
- Reopening or rewinding a finished chapter keeps it finished.
- Listen to one chapter, read another, let playback advance, kill the app: "Resume" opens the playing chapter.
- Different audio for the same chapter on two devices: the place carries over by text, not by seconds.
- Mismatched structure, stale timings or damaged contents: the chapter still opens.

## Playback

- Chapter transition on a locked iPhone.
- Next chapter still generating, failed, or missing.
- Opening another chapter or book during playback.
- Audio removed or chapters reordered during playback.
- Last chapter ends.

## Speech and storage

- Time to first sound; generation speed against playback speed, on a physical iPhone.
- Queue resumes after a relaunch or interruption.
- Audio size per hour and temporary space during generation.
- Low space during generation.

## Sync and backup

- Two devices, both reading the same book.
- Generate on Mac, listen on iPhone.
- Free audio on iPhone, then sync: Mac keeps its audio and iPhone does not fetch it again.
- Older peer edits a book: book fields survive.
- Older peer reorders or removes chapters: the chapter list still works.
- A (new) → B (old) → C (new), then C syncs with A: the book is fully restored on C.
- Cleared value (author, progress) stays cleared after sync.
- Restore a backup over a newer and an older library.
