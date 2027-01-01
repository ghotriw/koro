# Phase 4: audio that stays

**Agreed before code** (28 December 2026). **Done** on 1 January 2027.

**Release preparation.** [Releases](releases.md) cover the three local packages and the manual GitHub Actions
workflow. A version entered on main starts a tag build with separate Android signing, followed by a draft
with checksums and notes from commit messages. The draft step has been tested offline. The full workflow
still needs a GitHub run. Check the permanent Android key, devices, notices and attestations before publishing.

**State:** of 4a the core is there (`koro-work`), and on Apple the download with pause, the end of the app in the middle, the settings with the
voice, and the offer of the model where a text waits for it. Android has the same, with "Cancel" in the place of the pause. Both were tried
with the published pack of Phonon, which then spoke, in a simulator and in an emulator, and by the developer on the Redmi and on the iPhone. On the
iPhone the download goes on while the app is in the background. Who throws the app out ends it, as iOS does with all background downloads, and "Resume" goes on. All packs are published;
`scripts/model-packs` builds the Phonon packs and pins the aligner published by speech-align. A book gets its own voice (13) together with
its screen in 4b, since it could not be changed before.

Of 4c the rule for a recording that does not fit is measured (22), and the core is there: `chosen.rs` in `koro-library` keeps the chosen files, `work.rs` converts
a recording step by step and aligns it, `fit.rs` has the rule, and the player waits for a chosen file instead of an `AudioSource`. `RecordingFile` in
both apps converts the recordings (18). Both apps have the screens, and Play has the chosen file aligned. All of it was tried in a simulator and in an
emulator, with the real files dialog and the real aligner: a recording that was made 1.25 times faster has every word within 0.15 s of its place. A chapter of 56 minutes (8,600 words) took the
Redmi 7 minutes with the app on the screen: 3:37 to convert it, 3:33 to align it, with 422 MB of memory at most. The developer aligned a recording and tried
the slider of the lock screen on both phones (by 1 January 2027); on the Redmi the words were also right after an edit. A new entry with a recording (23) came to Android in 4d.

Of 4b the encoders are tried (8, 14), the core has the queue (`jobs.rs` in `koro-library` keeps the jobs, `work.rs` in `koro-work` does them), and both apps use it:
`WorkModel` gives it a thread and calls it when there can be something to do, `SpeechFile` encodes, and the audio of a book has its screen, that of another entry a
sheet in its reader. A book is made whole and then plays, with the real engine, in a simulator and in an emulator. The developer tried it on both
phones (29 December): on the Redmi speech comes at once after Play in the middle of the work, and the chapter goes on after the pause; on the iPhone it goes on after a minute in
the background.

**4d. Android library (29 December).** The library can make folders, edit and move folders and books, and delete them with
the count and the membership the user agreed to. A folder takes Markdown entries and text files. An entry can be edited,
moved, put in order, marked finished or unfinished, copied and deleted. A chapter can be marked from the contents of its book.
Notes at the top of the library lead to their place. A new entry is saved first, then the recording is copied and queued for
alignment with the tools of 4c. A failure to copy leaves the text in the library.

Android reads the original title and Markdown together with `entryForEditing`, also on a conflict. The editor compares
the title before trimming a replacement, so editing the body alone leaves spaces in an imported title intact. On a conflict the user can keep
writing, take the other version after copying their own title and text, or replace only the fields they edited. Losing a recording needs
a separate yes. Both editors get the hash of the recording at risk in the error and send it back with consent.
The edit checks that hash in its transaction. If a different recording would be lost, the editor asks again.
After deletion the text can be copied or saved as a new entry if the folder is still there.

On Android each entry, each note comment and each folder's new entry has a private draft file outside the library. This
supersedes the in-memory limit in phase 2. A worker replaces the file atomically with the latest pending edit, including
the original values for conflict checks. A new draft also has a UUID. Before asking the core to add the entry, the
editor waits until that UUID and the latest text are on disk. The core checks the ID in the transaction that adds the
entry. A repeat returns the same ID without touching a later edit. A tombstone gives EntryDeleted. The explicit
“Save as a new entry” action generates another UUID. `addEntryWithId` is a call of its own, and Apple, whose drafts are not kept, uses `addEntry`.
A draft file that is damaged is given up with a message, so that the entry can be edited.

On reopening, a draft whose ID names an existing entry has already been saved. The editor removes it and starts
fresh. EntryDeleted on a read also covers an ID never used, so the draft stays. Other read errors leave the draft in
place and block editing until the check can be completed. Android checks the UUID while decoding the file,
before calling UniFFI. Failed writes and discards remove the temporary file too. A cleanup failure after commit is reported separately and cannot turn Save back on.

Text files are copied one at a time in selection order. Fetching a document and preparing a cover run outside the
queue of library changes. A failed import names the file and the next one is still tried. The entry title takes one
line, with the buttons outside the scrolling fields. An unchanged folder name keeps its original spaces.

Entry, comment and folder saves belong to the process's library model. A restored screen uses its saved key to find
the pending save or its result. The folder editor keeps the original ID and properties across the cover picker, so a
change made elsewhere to an untouched property survives. A recording in a draft has a persisted read grant when the
provider allows one. The user is told when access is temporary. A file that cannot be opened before Save leaves the
draft in place. Once the core returns the new ID, the editor attempts draft cleanup before starting the copy. A failed copy leaves
the saved entry and reports why it has no recording. Android releases unused recording permissions only when
opening the library, when no copy is running. It scans only new-entry drafts and keeps every URI they reference.
If the directory cannot be listed or any new-entry draft cannot be read, it releases nothing.
A new-entry draft without a UUID is damaged.

Android opens the menu of a folder or a book with a long press and moves entries with Move up/down. It uses the system
document picker for covers and audio, and a sheet for all notes. Visual polish is in phase 6.

**4d checks.** The JVM tests restore a long entry and comment in fresh models, check the original values and remove the
draft. On the API 35 emulator the tests create a folder and entry, edit through a conflict and a deletion, discard a draft,
mark both ways and choose a font. They also use the real core for moves, ordering, text import, notes and deletion with
changed contents. A JVM test recreates the editor during the add and checks the single entry and the recording with a fake worker.
The parent checks the disk after ending a child JVM immediately after a simulated commit and during the audio copy.
The tests also inject a failed deletion and a blocked download. The Rust test retries the same ID after an edit and
after deletion. The emulator restores the
screen during an add and restores a folder editor after another change to the folder. On the Redmi the developer
chose a file and aligned it, and a new entry that was being written was there again after Koro had been swiped away (1 January 2027).

On the iPhone Koro keeps the screen on while it makes something. On Android it need not (31).

The behaviour is that of koro-swift: `books-speech.md` as changed by `books-live-speech.md`, `SpeechWork`, `AudioQueue`, `AudioJob`, `BookAudio`,
`AlignmentBookCreationService`, `KoroAlignment` and `KoroModels`, with their tests. This page says who does what here, and where it
differs.

After this phase the user can download the models in the app, choose a voice, make the audio of a chapter or a whole book, give
a chapter their own recording, and remove the audio again.

What is there already: speech on the fly, `install_audio` and `remove_audio` with their crash tests, the voice of a book, the directives of a transcript, and an `Aligner` that finds words in a file. The core
decodes MP3, AAC, ALAC, FLAC, Vorbis and WAV itself. The encoder is the system's.

## Who does what

| Part | Does |
|---|---|
| `koro-library` | Keeps the jobs and the chosen files. Installs a result together with the end of its job, if it still fits |
| `koro-work`, new | Everything about doing jobs: which is next, whether it is still needed, what interrupts it, what goes on and what starts over. It owns the loaded models, for the player too. Tested with a real library and a fake speaker, aligner and tools |
| `koro-speech` | Speaks and aligns |
| `koro-playback` | What plays, whether speech is wanted, and what a chapter waits for |
| `koro-ffi` | Hands the calls through, and nothing more. `SpeechEngine` moves from here to `koro-work` |
| The app | Encodes and converts audio, downloads files, shows the screens. It decides nothing about jobs |

The core still starts no thread. The app has one thread for this work, beside that of `make`:

- **`work(tools)`** does the next job and returns what became of it, or that there is nothing to do. The app calls it again until there
  is nothing. It is worth another call when the library tells of a job (`Changes.jobs`), a model came, the player no longer wants speech
  (`Answer.wants_speech`), or the app is back from the background.
- **`tools`** is what the core needs of the system, called on the same thread. The library is free then, but the engine is speaking: nothing
  there may install or delete a model, or wait for that, since it waits for the engine.
  - an encoder: open a file, take samples, finish or drop it;
  - a converter of a recording into the final file, with what to leave out at its start and its tempo, which does a piece with each call;
  - the free space;
  - the progress, for the screen only, at most once for a percent.
- **Whether to go on** is another matter than the progress. The core looks after every block of sound, without a call to the app. Between
  two pieces of a conversion, which the app does, the core looks too. On the Redmi the engine has to be free within a second after Play (0.96 and 0.81 s on 1 January 2027, with the sound 5.3 and 7.5 s after Play);
  a pause of speech takes 0.3 to 0.6 s there today. For the aligner that is ten seconds of the recording, about 0.7 s; its last step
  cannot be stopped, and is measured.

## Jobs

1. **One job for an entry at most, one at a time in the app,** stored in the library and told to no other device. Asking again raises
   the one that is there; one that failed is tried again only by the user.
2. **Single entries use the same queue.** In koro-swift their work was lost with the process. One way for both is simpler, and an
   entry's audio is then also made after a restart.
3. **The store knows only "queued" and "failed, and why".** Which job runs is known by the process that runs it, and whether a model is
   missing is seen when the job is looked at. So nothing has to be put right after a crash: a job that was running is queued.
4. **What a job is for** is stored: *create* (there is no audio), *replace* (it is outdated), *regenerate* (the user's "Generate
   Again"), *align* (this chosen file). So is the audio the entry had. Before every start it is checked that the job is still
   needed. One that is not goes without a word:

   | Job | Still needed while |
   |---|---|
   | *create* | there is no audio, and no file is chosen |
   | *replace* | the audio is the one it had, it is still outdated, and no file is chosen |
   | *regenerate* | the audio is the one it had, and no file is chosen |
   | *align* | this file is chosen, and the entry has the recording it had, or still none |

   So generated audio that comes from another device does not end an *align*: the result replaces it. That device could not know of the
   file. Another recording does end it, and the chosen file stays. Choosing a file removes a job that would speak,
   and "Generate" and "Generate Again" are not offered until "Use the Book's Voice" gives the file up.
5. **A job remembers what it was begun with** (`JobInput`): its ID, the identity of the text, the audio the entry had (for an alignment only a recording), and the voice, speed
   and version of the model, or the chosen file with its tempo and encoding. It is compared at the start, after every change of the library that
   touches the entry or its book, when the job goes on, and in the transaction that installs the result. What does not fit ends
   the work at once, and the job is looked at anew. So no chapter has two voices, and nobody waits 20 minutes for nothing. IDs
   are random and never used again. Another choice of file or a cancelled job removes the job, so its ID tells an old result.
6. **The order:** first what the user listens to and waits for, then what was asked for a single entry, then the chapters of a book in
   their order. A higher one interrupts.
   **Editing a text does not take back what was asked for.** Generated audio goes with its text, and a *replace* or *regenerate* that waited becomes a
   *create*. Koro-swift drops the job, and nobody tells the user. Two books are made one after the other, the one asked for first before the other, also when more of its chapters are asked for later.
7. **Listening comes first.** No job runs while speech on the fly plays or is wanted, also between its refills. A file that plays holds
   up nothing.

### Going on instead of starting over

8. **Speech that is interrupted goes on from its last whole group,** and does not start over as in koro-swift. A chapter of an hour takes the
   Redmi about 25 minutes, and every Play would throw them away.
   - **One such unfinished file at most.** It is kept while the user listens or the app is in the background.
   - **It is dropped** when another job starts, its input changes, its encoder fails, or its model is deleted. The job then starts over.
   - After the end of the process every job starts over. An alignment always does: 10 s on the iPhone, 4 minutes on the Redmi.
   - The encoders bear it (29 December). On the Redmi and in the emulator ten minutes in the background, on the iPhone eleven, of which it was
     stopped by the system for the last eight and a half: the file went on without a gap. On the iPhone one was also being written while the app went to the background.
9. **Samples go straight to the encoder,** group by group, and no uncompressed file is written. Koro-swift wrote one of 350 MB for an hour
   and encoded it afterwards. That came from its first version, whose code calls the file "safe and simple"; no other reason is
   recorded. The last group is held back until it is whole, which is some megabytes at most. So there is also no
   second stage in the progress.
10. **Half-made files are in a folder of the library** that is emptied when it opens.

## Generating

11. **Audio of a book is outdated** when its voice, speed or model is not what the book has now. It stays and plays until the user makes it
    anew. Editing the text removes it, as today, so no hash of the input is needed: `AudioOrigin::Generated` has all three.
    **"Generate" for several chapters** takes those with text and without a chosen file that have no audio or outdated audio. The others
    are passed over: with a recording, a chosen file, current audio, or audio that is on another device.
12. **The version of a model is a name of its own in the manifest,** the same for Core ML and the CPU. The commit of the download differs
    between them, so audio made on the Mac would be outdated on Android after a sync. Files can also
    be packed anew without making every book outdated.
13. **A book gets the app's voice when it is imported,** as in koro-swift, and keeps its own from then on. Today the apps
    pass none, and such a book follows that of the app; it gets it for good with its first job.
    **An entry outside a book** has no voice. "Generate Audio…" asks for voice and speed, beginning with those of the app, and the job keeps
    what was chosen. A later change of the app's voice neither changes the job nor makes the audio outdated, as in koro-swift. There "Start" also made it the voice of the app; here that is changed only in the settings, so
    that audio for one text does not change how the others are spoken.
14. **Speech is AAC, 48 kbit/s, mono, 24 kHz.** Koro-swift takes 64; 48 saves a quarter, 7 MB an hour. Compared on 29 December, six
    pieces in three voices, 103 s, with the original, by Zimtohrli (times 1000, less is better) and ViSQOL (more is better), on average:

    | kbit/s | Apple | Redmi |
    |---|---|---|
    | 64 | 0.25, 4.71 | 0.50, 4.70 |
    | 48 | 0.73, 4.67 | 2.09, 4.57 |
    | 40 | 1.26, 4.65 | 2.33, 4.59 |
    | 32 | 7.33, 3.34 | 6.29, 3.55 |

    The quality breaks down at 32. The user heard no difference between 64 and 48 in the three worst places of the Redmi.
    40 would save only 3.6 MB more. The core counts with this number too: the free space (16) and the pace of speech.

    The words must be where they are heard: an encoder puts some silence
    first, and the file has to say so. Tried on 29 December with speech given in blocks of an odd size, on the iPhone 14 Pro, the
    Redmi, the Mac and an emulator with Android 15. The words are within 0.01 ms of their place in `AVPlayer` and in ExoPlayer, also in a file of the other system.
    - **Apple:** `AVAudioFile` does all of it. A minute takes the iPhone 0.18 s.
    - **Android:** the encoder (`c2.android.aac.encoder`) puts 2048 samples first, 85 ms, and does not tell. `MediaMuxer` does not
      write it down, so the file is written by Media3's `Mp4Muxer`, which makes an edit list of the packets with times before zero.
      Apple's systems believe it only together with a `roll` group, 54 bytes that Media3 does not write; without it they leave out
      88 ms of the sound. We add it to the closed file. On Android 15 the end of the sound gets lost (96 ms) unless some silence
      is fed after it. A minute takes the Redmi 2.7 s. `SpeechFile` in the app has all this, and `EncoderActivity` of
      the probe measures it on a phone.
15. **"Generate Again" over a recording** asks first, since the recording may be the only copy. The core is told which one the user agreed
    to lose, and refuses when another one came meanwhile.
16. **A text with nothing to say** fails with that reason and leaves the entry as it was.
    **So does a job without enough free space,** which says how much it needs, and the next one follows. It is looked at before a job begins or
    goes on, and before a chosen file is copied; a disk that fills up later fails the job in the same way. The estimates, half as much again
    for safety: speech takes 22 MB an hour, its length guessed by the characters a second of the chapters made here, at first 15; a
    recording takes its length after `{skip}` and the tempo at the bit rate chosen, or its own size when it is only copied; a copy its size.

**Removed audio is no audio** (decided on 1 January 2027, in place of the freeing of koro-swift). The user can remove the audio of a chapter.
Koro-swift does it to save space: the chapter stays "freed", "Generate" passes over it, and a command of its own fetches the file again. But an hour takes
22 MB, and who has finished a book deletes the book. So who removes audio does not want it, and the chapter is from then on as one that never had any: the screens say
"No audio", every "Generate" takes it, and it is spoken on the fly, outside a book too. There is no state "freed" in what the core shows, and none is to be added.
**It is removed everywhere,** generated or a recording: the record says "no audio" in a later version, like any other change, and a sync takes that to the
other devices. Nothing remembers that it was removed, and nothing in the screens tells devices apart.
Koro-swift refuses to remove a recording, since it may be the only copy. Here a warning of its own says so, and it is removed alone, not with the selected
chapters. The yes counts for the audio the user was asked about, told by its entry, its hash and whether it is a
recording: other audio that came meanwhile stays. So does that of a chapter whose job is still to be done, or that plays. The apps always ask, since on a phone it takes hours to make audio again.

## The user's own recording

17. **Choosing a file copies it** into the library's folder at once and is known to this device alone. Nothing is aligned
    before "Align", or Play on a chapter that has a chosen file. The copy goes when its audio is installed, when another one is
    chosen, with "Use the Book's Voice", and with the entry. A failed or cancelled job keeps it.
    Tempo, bit rate and "Stereo" are stored with the choice, so that Play needs no settings; to change them, choose the file again.
    "Align" over a recording asks first and is told which one the user agreed to lose, as in 15.
    **Play** has the file aligned (`align_to_listen`), each time the user begins to wait for it. While they wait it goes before every other job and interrupts it. The
    player tells the engine whom the user waits for (`set_awaited`), and nothing of that is stored: who is left waits in line again. It does not try again what
    failed, nor replace a recording: there the player shows "Try Again" or "Align", as koro-swift does. A job that was cancelled comes back with the next Play.
    **The synced `AudioSource` goes.** In koro-swift the choice of a file is told to the other devices at once: there the chapter can no longer be
    spoken, and no recording comes until it is aligned. Now an entry is of a recording once it has one, which `AudioOrigin`
    says already. Without audio it is spoken everywhere but on the device where a file is chosen. A recording is given up by
    "Generate Again", with a question (15), and no more by a switch.
18. **First the final file, then the alignment on it.** The system leaves out the start (`{skip}`), changes the tempo and encodes. A
    file that fits is only copied. **Always AAC-LC,** with bit rate, and stereo if wanted; 64 kbit/s, mono, is
    the default. Koro-swift also offers Opus, in a CAF file, which Android does not know. A chosen file in Opus is converted, if the system can decode it.
    So is one in HE-AAC, also when nothing else would change: `speech-align` decodes AAC-LC alone (Symphonia refuses SBR).

    A file fits when it is AAC-LC in MP4, alone in its file, nothing of it is cut out, and it has no more bits and channels than
    wanted. Koro-swift wants the same bit rate and encodes one of 48 kbit/s anew for 64, which only loses.
    - **Apple:** `AVAssetReader` reads, cuts and changes the tempo (`.timeDomain`), and `AVAudioFile` encodes, as for speech. The rate is 44.1 or 48 kHz,
      and 24 kHz for two channels in less than 64 kbit/s, as in koro-swift.
      iOS interrupts the reading of an app that it stops in the background (`AVErrorOperationInterrupted`). That is no error: the next step opens it
      again where the file ends. Tried on the iPhone, 41 s in the background in the middle of a chapter: the sound after it is at its place to the sample.
    - **Android:** `MediaExtractor` and the decoder of the system read, Media3's Sonic changes the tempo, and the encoder of the speech encodes. The rate
      of the recording stays, since Sonic would change it badly; only one above 48 kHz becomes 48.
      What the user cut out of an MP4 file is often still in it, and only its list of edits (`elst`) says so. `MediaExtractor` plays it all, so the app
      applies the list itself; parts in another order than in the file are refused. Apple's systems do it alone.
      The system leaves out 6.5 ms too much at the start of Opus in an MP4 file; Ogg is right.

    A lesson of 5:47 in MP3 was converted on the Mac and in the emulator, to mono and to stereo: the sound is at its place to the sample, by the
    decoders of Apple and of ffmpeg, and the aligner finds the same words at the same times as in the MP3 (768 of 769; the worst is 40 ms beside).
    A conversion takes the Mac 1.2 s, the iPhone 18 s for a chapter of 56 minutes (30 s with another tempo), and the Redmi 33 to 37 s, so an hour about 6 minutes; on its slow cores, where Android can put an app in the
    background, three to four times as long. Half of that is handing the decoder one MP3 packet of 26 ms after the other. The encoder gets much at once,
    since every call of a codec takes the Redmi about a millisecond. A piece takes at most 0.5 s.

    **Why no Opus (decided on 29 December).** In an MP4 file it was tried on both phones with clicks at known places, in the samples that the player decoded (iOS 27.2.1; Android 13 with Media3
    1.11.2). Both encode and play every rate, but as the systems write the files the sound is not where it should be, and no error says so:

    | Made on | Played on | Opus | AAC, 64 kbit/s |
    |---|---|---|---|
    | iPhone, Mac | iPhone | right | right |
    | iPhone, Mac | Redmi | 299 ms early, the beginning lost | right |
    | Redmi | iPhone | 6.5 ms late, the end lost | right |
    | Redmi | Redmi | right, the end lost | right |

    Media3 copies the header of Opus (`dOps`) between MP4 and its decoder without turning the bytes around: MP4 has the highest first, the
    decoder's header the lowest. So Apple's 312 samples to leave out are read as 14,337, and what Media3 writes is wrong in the same way.
    With the delay in the edit list alone, the number in `dOps` set to 0 and silence fed after the end, short files were right on both
    phones, but the specification of Opus in MP4 does not allow that 0. An hour, mono at 64 kbit/s, takes the iPhone 18 s as Opus and 16 s as AAC, the
    Redmi 134 s and at most 266 s (other trials ran beside it), and the sizes are about the same.
19. **`{ignore}` is silenced in the samples given to the model,** with its times divided by the tempo. No second file is made.
20. **What is not spoken is not looked for:** the parts from `Transcript::unspoken` are blanked in the text for the aligner, so every
    place stays the same.
21. **A mistake in the directives is said before the work begins,** with the line it is in.
22. **Words the recording leaves out get no time.** If the recording does not fit the text, the job fails and the audio stays as it
    was. Koro-swift installs whatever comes out, also for the wrong file. **A recording fits when some stretch of the text is surely in it:**
    - a fifth of the words, but at least 10 and at most 50, or the whole of a shorter text;
    - their scores are 0.5 on average, where a word that is not found counts as 0;
    - from the first to the last of them there is at most a second for each word.

    Words the model cannot read, without Latin letters or digits, are left out of the count: nothing tells whether the recording says them.

    Measured on 29 December with 451 pairs of six books of LibriVox and four other recordings: of 198 good ones, also cut to a quarter, in noise, faster or
    slower, by another reader, it refuses only the six with 5 of 20 words; of 245 wrong ones, other chapters, books and an Italian one, it takes none. The other good
    ones have at least 0.83, the wrong ones at most 0.44, in 247 pairs with the model of Android too. The share of words that are found
    does not tell them apart: 24% in a quarter of the right recording, 100% of a short text in the Italian one. Without the limit of the time
    43 wrong ones pass.

    What it lets through: a part of a chapter, an abridged edition, another translation. Of 120 recordings that were cut, 51 give the 1 to 4 words after the cut a
    time at the very end of the sound; that is left so. In all 22 whole recordings the last word was found.
23. **A new entry with a recording** is there at once, with its text and a job. In koro-swift it came only after the alignment, and a
    failure left the user with nothing but the open window.

## Models

24. **Two packs for each system,** `phonon` and `aligner`, each with a manifest in the core: address, commit, size and SHA-256 of every
    file, and the version of the model, and how much it takes once it was used: Core ML keeps a compiled copy beside the files of `phonon`,
    250 MB together. That is what the check of the space, the settings and "Delete" count. The voices are read from it, so one can be chosen before the download. Offered
    are the 30 narrators of the catalog, five more than in koro-swift.

    | | Apple | Android |
    |---|---|---|
    | `phonon` | On Hugging Face, from koro-swift, 133 MB | [The q8 weights and 30 voices](https://huggingface.co/ghotriw/koro-phonon-40m-en-cpu), 83 MB |
    | `aligner` | [Compiled by speech-align](https://huggingface.co/ghotriw/speech-align-conformer-ctc-small-en), 28 MB | In the same repository, 46 MB |

    speech-align publishes all formats in one repository. Koro pins one commit and downloads only the files for its platform.

25. **The core says which files are missing, checks them and installs the pack with one rename.** The app only downloads, and gives each
    file to the core from wherever the system has put it.
    A file that was checked is not loaded again, and one that is damaged is. The manifest is part of the app, so a new version comes only with a new app.
    The old one goes once the new one is there and the engine
    has finished what it speaks, or at the next launch: the engine reads files of its model also after it was loaded.
26. **The download goes on without the app:** a background `URLSession` on Apple, as in koro-swift, and the system's `DownloadManager`
    on Android. The latter cannot be paused by the app: "Cancel" there keeps the whole files and begins the current one again.
    So `ModelsModel` on Android keeps no download itself: once a second it looks at those the system has, and takes over the ones of an
    earlier run in the same way. What the user cancels in the notification of the system is cancelled in the app too, also when
    the app was not there: a new run begins nothing by itself.
27. **A job without its model waits** and says which one is missing, with the download beside it. The others go on. The player's
    `Waiting(Model)` gets the same button.
28. **One owner of the loaded models,** in `koro-work`: the player, the jobs and the settings ask it. One model is in memory at a time. "Delete" is
    refused while speech is wanted or a job runs; an unfinished file (8) is dropped. Models are never backed up.

## What the player says

`Waiting` gets what koro-swift had: a job that is queued or running, with its progress; one that failed, with "Try Again"; a file that
is chosen and can be aligned. The rest is there already. When the audio comes, playback starts at the place the user chose, if
they still want it to play. That rule and its tests are there since 3a.

Audio that is on another device alone comes with the sync of phase 5.

## Away from the screen

29. **iPhone:** work stops in the background, as in koro-swift, and goes on when the app is back. An hour of speech takes it 2.5
    minutes. The system has a way to go on (`BGContinuedProcessingTask`), but the Neural Engine needs an entitlement there; it is left
    for later. By Apple's documentation iOS 27 wants that entitlement for any use of the Neural Engine in the background, so also for speech on
    the fly. On the iPhone 14 Pro it speaks behind the locked screen without it (`phase-3.md`).
30. **Mac:** work goes on, and the Mac does not fall asleep meanwhile.
31. **Android:** work goes on with the screen off, in a service of its own beside that of the player (`WorkService`), with a notification that shows the
    progress and cancels all.
    - **The type is `mediaProcessing`,** and `dataSync` on Android 13 and 14, which do not know the first. Since Android 15 either may run for
      [six hours of a day](https://developer.android.com/develop/background-work/services/fgs/timeout) in the background, and has six new ones once the user
      opens the app. Then the work pauses, a notification says so, and it goes on when Koro is opened. On 13 and 14 there is no limit. `specialUse` has
      none either, but is meant for what no other type covers, and Google Play reviews it.
    - **The service stays while the work waits for a listener:** Android lets none begin in the background, where the listening may end. It is there only while the core
      has a job that can be done (`to_do`).
    - The user is asked for notifications when the first audio is made. Without them the work goes on all the same.
    - Tried in the emulator with Android 15: the screen off in forced Doze, the limit set to 20 s, cancelling in the notification, listening meanwhile, and swiping the app
      away, which ends nothing.
    - **MIUI lets it work.** On the Redmi (1 January 2027, Android 13, MIUI 14, no setting changed) it made audio for 31 minutes with the screen off and without a cable: the same
      process, its service in the foreground, and 3.6 cores busy on average, in the light Doze too. The battery went from 100 to 94 % and from 27 to 33 °C.

## Screens

Both systems get all of them, on Android in a plain form:

- **The audio of a book:** voice and speed, and for each chapter its audio, its chosen file and its job. Generate selected, all, or from here
  to the end; align the chosen files; remove audio; cancel; for one chapter also "Generate Again", "Choose File…" and "Use the Book's Voice". A
  question comes before audio is replaced. Both apps omit chapters without text from the audio screen. The contents and reading order stay the same.
- **An entry outside a book:** "Generate Audio…" and "Align with Audio File…" with a tempo, in the reader. A new entry can be begun with a
  recording.
- **Settings:** the app's voice and speed, the bit rate of recordings and "Stereo", and the models with their size and "Delete".
- **Choosing a file:** it asks for its speed, 0.5 to 2. In a book it is then only chosen, and "Align" is a button of its own, also for all chosen files at once; outside a
  book it is aligned at once. Koro-swift chooses the file of a chapter without a speed. On Android the file is copied while the user goes on, since the system can end the
  screen that waits for it. Where the entry has a recording, or is no chapter, the button that gives the file up is "Remove the Chosen File" and not "Use the Book's Voice".

## Order

Each step ends with something to try on both systems, and with a commit once it is agreed.

1. **4a. Models.** Manifests and checks in the core with the tests of `KoroModels`; the downloads; settings with models and voice. Publishing
   the packs comes first and needs the developer's yes. *Check:* a fresh installation speaks without a cable, and a download survives the
   end of the app.
2. **4b. Generating.** First the encoders on both phones: the place of the words, a pause of ten minutes, the background, and a file of each
   played on the other. Then the queue with the tests of `AudioQueue` and `SpeechWork`; the
   screen of a book. *Check:* a book on each system, with Play in the middle of the work, and the time until the Redmi's
   engine is free; the app killed during a job leaves no
   half-made audio, and the job starts again.
3. **4c. Recordings.** First the share of words found in recordings of another chapter, reader or book (22). Then conversion, directives, aligning, chosen files, entries with a recording. *Check:* a book aligned on each system; a
   whole chapter on the Redmi with its time and memory; the lock screen's slider, which waits for this since 3c.
4. **4d. Android catches up in the library.** Added on 29 December, taken from phase 6: a sync can be tried in both directions only when both systems can change
   everything, and the core has all of it already. It comes before the work in the background, which it does not need. The rules and questions are those of the Apple app; the look stays plain until phase 6.
   - Folders: make, change, move and delete them, books too.
   - Entries: write, edit, move, order and delete them, add text files, and begin one with a recording (23).
   - The notes of the whole library.
   - The font and the size of the text in the reader.
   - "Mark as Finished" and "Mark as Unfinished".

   *Check:* on the Redmi a folder with an entry is made, edited, moved and deleted, also with a recording and with notes; nothing that is written gets lost when the
   system ends the app or the text was changed meanwhile.

5. **4e. What is left:** removing audio (done on 1 January 2027), the background on Android (31, done on the same day), and two
   measurements of 1 January. From Play to the sound on the Redmi while it makes audio: see "Whether to go on". On the iPhone 14 Pro 14 minutes of work gave 4.7 hours of speech, 20 times
   real time, the second half 4 % slower than the first; the phone got warm and an old battery went from 28 to 12 %. Runs of hours were dropped: half an
   hour on the Redmi showed neither heat nor a stop, and what ends early loses one chapter at most.

## How it is tested

- The rules of the queue against a real library with a fake speaker and a fake encoder, the tests of koro-swift first.
- Random histories, as for the player: jobs, interruptions, edits, deletions, merges, models that come and go, and the end of the app at
  any moment. Always: one job for an entry; no recording lost without a yes; no audio installed for another text, voice or
  file; no file that nothing names; and whatever was asked for is made in the end, has failed with a reason, or is no longer needed.
- An interrupted and continued text gives every word once and in order, with times that fit the sound.
- The crash tests get the end of a job.

## Not in this phase

Kokoro, sharing a chapter as a file, fetching from another device, and generating ahead, which koro-swift dropped too.

## Agreed on 28 December 2026

All seven as proposed.

1. **Does Android go on with the screen off?** A book of ten hours takes the Redmi over four hours, so with the screen on only it is of little
   use there. Yes, with a notification that shows the progress and can cancel, as a step of its own (4e).
2. **Opus for recordings (18).** Kept beside AAC, in an MP4 file, if the phones play it well. They do not, so it is AAC alone.
3. **Going on after an interruption (8)** instead of starting over. Yes, within the limits there.
4. **A recording that does not fit the text (22)** fails instead of being installed. Yes.
5. **The model of the aligner on Apple** could also be a part of the app, 26 MB larger for everyone. It is downloaded, as on Android.
6. **No synced source of the audio (17).** Yes.
7. **Where the three new packs are published.** On Hugging Face beside that of koro-swift, with the licenses and credits their
   authors ask for (Gradium: CC BY-NC 4.0; NVIDIA: CC BY 4.0).
