# Book support test scenarios

Detailed checks for [books-plan.md](books-plan.md). Add a scenario when a bug or a real book reveals a new case.

Phase 0 measurements have no pass thresholds. Speech and reader checks from Phase 4 on use the targets Phase 0 sets.

## Control books

Keep a list of real books used for checks (not committed): short and long fiction, one with nested contents, one technical, one without contents, one with a single huge chapter, one with 200–300 chapters.

## Format versions

Older libraries, backups and peers are not supported until the first public release with books (see [AGENTS.md](../AGENTS.md)).

Required:

- A new build with the same format versions opens the library unchanged: entries, notes, positions and audio.
- A peer with another sync protocol version is refused with a message; nothing is exchanged.
- A peer with the same protocol but another document schema or projection version is refused with a message; nothing is exchanged.
- A backup with another backup format, document schema or projection version is refused before anything changes.
- A backup with a missing or damaged chapter document is refused before anything changes.
- A store or file that fails to open is reported; no data is deleted automatically.
- A cleared value (credits, progress, `finishedAt`) stays cleared after sync.

## Import

Required:

- No text lost or duplicated compared with the spine.
- Chapter order and titles; preface, dedication and afterword present.
- Markdown-like characters in the book (`*`, `_`, `[`, `` ` ``, `\`, `~`) appear as written and are not formatted.
- XHTML is decoded once and stored literally: `&amp;` shows `&`, `&amp;amp;` shows `&amp;`, `&lt;b&gt;` shows `<b>` as text, and a numeric reference shows its character.
- UTF-16 ranges stay correct with emoji, surrogate pairs, combining characters and right-to-left text.
- The projection fixtures give the expected text, ranges and anchors; a document round-trips through the codec unchanged.
- The reader's attributed string equals the projection, with headings, emphasis and lists styled.
- An ordered list starting at 3 shows and projects `3. ` and `4. `.
- A marked footnote referenced in its chapter becomes a detached note; an `<aside>` sidebar without note semantics stays in the text; notes in a separate file stay a chapter, a `noteref` to them keeps a qualified target, and an unmarked link stays a link.
- The same note referenced twice is stored once.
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

- Tapping a note reference shows the note's text, for a detached note and for a note in another chapter; the reader does not navigate and the reading position does not move.
- A note reference with an unresolved target does nothing; an ordinary internal link is not followed.
- Restore a backup of a book on another device: the book is complete, positions and notes land on the same text, and the source file is restored if and only if the backed-up device had it.
- Restore a backup made without the source file on the device that imported the book: the local source file stays.
- An imported chapter cannot be edited.

## Reader and position

Required:

- Position restored after killing the app, with audio, without audio, after deleting and regenerating audio, and after changing voice or speed.
- Reopening or rewinding a finished chapter keeps it finished.
- Listen to one chapter, read another, let playback advance, kill the app: "Resume" opens the playing chapter.
- Book, one reading place: listen to the middle of chapter 3, pause, read on to the end of chapter 5, kill the app: Resume opens the end of chapter 5 in free reading; the mini-player still holds chapter 3; Play in the reader starts at the end of chapter 5. The same with reading on inside chapter 3 only.
- Book: a contents item without an anchor opens the chapter's start, not an older place inside it.
- Book: progress is 0 % at the start, follows the reading place backward and forward, and is 100 % when the last chapter plays to its end.
- Book: the reading place and its chapter move to a second device together, never one without the other.
- Book: listen to chapter 3, open chapter 7 from the contents while it plays, pause from the mini-player, press Play in the reader: playback starts at the place shown in chapter 7. The same, but Play in the mini-player: chapter 3 continues.
- Book: paused, read on within the same chapter, relaunch: the reader opens at the place read, in free reading.
- Book: paused, scroll a little so the paused word stays on screen, press Play in the reader: playback starts at the place shown, not at the paused word.
- Book: choose a three-line last chapter from the contents, so the chapter before stays at the reading line, press Play: the last chapter plays.
- Book with all audio generated: read without starting the player; the reading place is saved and no chapter's audio position changes.
- Book: generate or replace the audio of the chapter where reading stopped; the reading place stays.
- Book: restore a backup whose reading place differs from the audio position; both are restored as they were.
- Different audio for the same chapter on two devices: the place carries over by text, not by seconds.
- A position derived during sync does not beat a newer position from a third device.
- Regenerate on Mac, then listen on iPhone before its next sync: after the sync, iPhone stays at the place listened last.
- A sync brings a newer text position for new audio that does not arrive. With matching text and local word timings, the old audio plays from that text position.
- The local entry wins the sync and its audio has no word timings. A peer sends newer seconds for different audio without a usable text position. Playback resumes at the exact local seconds.
- Listen after local word timings become unavailable, then replace the audio by sync or restore. The incoming seconds for the replacement are newer than the saved text position but older than the last local listen. Playback resumes at the incoming seconds and keeps their date.
- Edit the visible text on one device: a peer's older position in the previous text is not applied.
- A position, note or word timing recorded for another text identity (projection version or `renderedTextHash`) is not used as is: the position is not applied, the note is re-anchored by its quote, highlighting turns off.
- A change of formatting alone, in a Markdown or a document entry, keeps positions, notes and timings.
- Stale word timings are never used. Case 1: edit the text of an entry with an imported recording kept through the edit, so the timings match the audio but not the text. Case 2: new audio arrives before its timings, so the timings match the text but not the audio. In both: no highlighting, a word tap does not seek by those timings, playback saves seconds without deriving `textOffset`, and a text position is not turned into seconds. Once current timings arrive, both conversions work again.
- Seconds for new audio arrive before the file, then the file installs: playback resumes at those exact seconds.
- New text and a position in it arrive in one sync: the old position is cleared and the new one stays.
- Realigning the same audio file keeps the exact seconds, even if the words are split differently.
- Realign with other audio (More, Realign with Audio File…): the place in the text carries over and no old audio file stays in Documents. If the audio changes (sync, regeneration) while aligning, the result is refused with "The entry changed".
- Regenerating during playback keeps the place the player had reached.
- Several voice changes in a row without listening do not move the text position.
- An invalid range, stale timings or damaged contents: the chapter still opens. A document that cannot be decoded shows an error for that chapter; the others open.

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

- Starting from the middle of a chapter without audio generates the whole chapter, then plays from the chosen place.
- Generation speed against playback speed, on a physical iPhone, with the app active (baseline: about 27× on iPhone 14 Pro).
- The app goes to the background during generation: no crash, and the queue resumes on return.
- Queue resumes after a relaunch or interruption.
- Temporary space during generation.
- Low space during generation.

## Sync and backup

Required:

- Two devices, both reading the same book.
- A sync with no changes does not send documents or resources again. The source file is never synced; a device that received a book by sync has none.
- Delete a book on one device: its source file is removed on the importing device too.
- Generate on Mac, listen on iPhone.
- Free audio on iPhone, then sync: Mac keeps its audio and iPhone does not fetch it again.
- Free audio on iPhone, then rename the entry on Mac so its version changes: iPhone does not fetch the audio, Mac does not lose it.
- Free audio on iPhone, then a third device that has no audio syncs only with iPhone: it shows the audio as unavailable and does not wait for it.
- Restore a backup over a newer and an older library.
- Restore a backup made on a device that had freed a chapter's audio: the chapter opens as text, its audio shows as missing and can be fetched or generated.
