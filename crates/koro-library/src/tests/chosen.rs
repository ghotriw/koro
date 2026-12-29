//! Recordings the user chose: koro-swift's `ChosenFileTests`, without the work itself.

use super::*;

const FORMAT: RecordingFormat = RecordingFormat { tempo: 1.0, bit_rate: 64_000, is_stereo: false };

struct Test {
    library: Fixture,
    folder: Uuid,
    entry: Uuid,
}

fn voice() -> Speech {
    Speech { voice: "phonon:Anna".into(), speed: 1.0 }
}

fn one(_: &str) -> String {
    "1".into()
}

fn test() -> Test {
    let library = library();
    let folder = library.new_folder("Mine", None);
    let entry = library.new_entry(folder, "one two three");
    Test { library, folder, entry }
}

impl Test {
    fn choose_for(&self, entry: Uuid, contents: &str, name: &str) -> PathBuf {
        let file = self.library.staged(contents);
        self.library.choose_file(entry, &file, name, FORMAT, None).unwrap();
        file
    }

    fn choose(&self, contents: &str) {
        self.choose_for(self.entry, contents, "Глава 1.mp3");
    }

    fn align(&self) -> u32 {
        self.library.align(&[self.entry], &[], &one).unwrap()
    }

    /// The contents of the copies.
    fn copies(&self) -> Vec<String> {
        let files = std::fs::read_dir(&self.library.files.chosen).unwrap();
        let mut copies: Vec<_> = files.map(|file| std::fs::read_to_string(file.unwrap().path()).unwrap()).collect();
        copies.sort();
        copies
    }

    fn chosen(&self) -> Option<ChosenFile> {
        self.library.entry_audio(self.entry, &voice(), &one).unwrap().audio.chosen
    }

    fn input(&self) -> Option<JobInput> {
        let job = self.library.job(self.entry).unwrap()?;
        self.library.job_input(job.id, &one).unwrap()
    }

    fn finish(&self, input: &JobInput) -> bool {
        let file = self.library.place_to_make("made.m4a");
        std::fs::write(&file, "aligned").unwrap();
        self.library.finish_job(input, Made { file, words: vec![word(0, 3, 0.0, 1.0)] }, &one).unwrap()
    }

    fn install(&self, contents: &str, origin: AudioOrigin) -> String {
        let (file, text) = (self.library.staged(contents), self.library.entry(self.entry).unwrap().text);
        let new = NewAudio { file, origin, text, words: vec![word(0, 3, 0.0, 1.0)] };
        self.library.install_audio(self.entry, new).unwrap();
        self.library.entry(self.entry).unwrap().audio_hash.unwrap()
    }

    fn is_spoken(&self) -> bool {
        self.library.track(self.entry).unwrap().unwrap().is_spoken()
    }
}

#[test]
fn a_chosen_file_is_copied_and_nothing_is_aligned_yet() {
    let test = test();
    assert!(test.is_spoken());
    let recorder = recorder(&test.library);
    let file = test.choose_for(test.entry, "sound", "Глава 1.MP3");
    assert!(file.exists(), "the user's file is untouched");
    assert_eq!(test.copies(), ["sound"]);
    assert_eq!(test.chosen(), Some(ChosenFile { name: "Глава 1.MP3".into(), format: FORMAT }));
    assert!(!test.is_spoken() && test.library.jobs().unwrap().is_empty());
    let told = recorder.0.lock().unwrap().pop().unwrap();
    assert_eq!((told.entries, told.jobs), ([test.entry].into(), [test.entry].into()));
    assert!(test.library.file_names().iter().any(|name| name.ends_with(".mp3")), "it says what it is");
}

#[test]
fn another_file_takes_the_place_of_the_first_with_its_job() {
    let test = test();
    test.choose("first");
    test.align();
    let input = test.input().unwrap();
    test.choose("second");
    assert_eq!((test.copies(), test.library.jobs().unwrap()), (vec!["second".to_owned()], vec![]));
    assert!(!test.finish(&input));
    test.align();
    assert!(!test.finish(&input), "the same name is another choice");
    assert!(test.finish(&test.input().unwrap()));
}

#[test]
fn a_file_that_cannot_be_copied_leaves_nothing() {
    let test = test();
    let file = test.library.staged("0123456789");
    let choose = |file: &Path, format, free| test.library.choose_file(test.entry, file, "a.mp3", format, free);
    assert!(matches!(choose(&file, FORMAT, Some(14)), Err(Error::NoSpace { needed: 15 })));
    assert!(choose(Path::new("/nowhere/a.mp3"), FORMAT, None).is_err());
    for format in [
        RecordingFormat { tempo: 0.4, ..FORMAT },
        RecordingFormat { tempo: f64::NAN, ..FORMAT },
        RecordingFormat { bit_rate: 0, ..FORMAT },
    ] {
        assert!(matches!(choose(&file, format, None), Err(Error::InvalidNumber)));
    }
    test.library.refuse_to_store(true);
    assert!(choose(&file, FORMAT, None).is_err());
    test.library.refuse_to_store(false);
    test.library.delete_entry(test.entry).unwrap();
    assert!(matches!(choose(&file, FORMAT, None), Err(Error::EntryDeleted)));
    assert!(test.copies().is_empty());
}

#[test]
fn a_file_goes_with_its_entry_and_with_its_folder() {
    let test = test();
    test.choose("one");
    let other = test.library.new_entry(test.folder, "more");
    test.choose_for(other, "two", "b.mp3");
    test.library.delete_entry(test.entry).unwrap();
    assert_eq!(test.copies(), ["two"]);
    test.library.delete_folder(test.folder, test.library.folder(test.folder).unwrap().members).unwrap();
    assert!(test.copies().is_empty());
}

#[test]
fn aligned_it_is_the_recording_of_the_entry_and_the_copy_goes() {
    let test = test();
    test.choose("sound");
    assert_eq!(test.align(), 1);
    let job = test.library.job(test.entry).unwrap().unwrap();
    assert_eq!((job.kind, job.voice, job.is_single), (JobKind::Align, None, true));
    let input = test.input().unwrap();
    let JobTask::Align(recording) = &input.task else { panic!("it is a recording") };
    assert_eq!(std::fs::read_to_string(test.library.chosen_file(recording)).unwrap(), "sound");
    assert!(test.finish(&input));
    assert!(test.copies().is_empty() && test.chosen().is_none() && test.library.jobs().unwrap().is_empty());
    let entry = test.library.entry(test.entry).unwrap();
    assert_eq!(entry.audio_origin, Some(AudioOrigin::UserFile { name: "Глава 1.mp3".into() }));
}

#[test]
fn align_passes_over_what_has_no_file_and_generate_what_has_one() {
    let test = test();
    let other = test.library.new_entry(test.folder, "more words");
    test.choose("sound");
    assert_eq!(test.library.generate(&[test.entry, other], voice(), &one).unwrap(), 1);
    assert_eq!(test.library.align(&[test.entry, other, Uuid::new_v4()], &[], &one).unwrap(), 1);
    let kinds: Vec<_> = test.library.jobs().unwrap().into_iter().map(|job| (job.entry, job.kind)).collect();
    assert_eq!(kinds.len(), 2);
    assert!(kinds.contains(&(test.entry, JobKind::Align)) && kinds.contains(&(other, JobKind::Create)));
    let again = test.library.generate_again(test.entry, voice(), None, &one);
    assert!(matches!(again, Err(Error::FileIsChosen)));
    // Asked for by itself it is raised, and stays the same job.
    let before = test.input().unwrap();
    test.align();
    assert_eq!(test.input().unwrap(), before);
}

/// Either would hide what can be done now behind the error of something else.
#[test]
fn a_failed_job_goes_with_what_it_was_for() {
    let test = test();
    let fail = || {
        let job = test.library.job(test.entry).unwrap().unwrap().id;
        test.library.fail_job(job, None, JobFailure::OtherRecording, &one).unwrap();
    };
    test.library.generate(&[test.entry], voice(), &one).unwrap();
    fail();
    test.choose("sound");
    assert!(test.library.jobs().unwrap().is_empty());
    test.align();
    fail();
    assert_eq!(test.copies(), ["sound"], "a failure keeps the file");
    test.library.forget_file(test.entry).unwrap();
    assert!(test.library.jobs().unwrap().is_empty() && test.copies().is_empty() && test.is_spoken());

    // Without a file it takes nothing back.
    test.library.generate(&[test.entry], voice(), &one).unwrap();
    test.library.forget_file(test.entry).unwrap();
    assert_eq!(test.library.jobs().unwrap().len(), 1);
}

/// The device it comes from could not know of the file.
#[test]
fn speech_that_comes_meanwhile_is_replaced_and_a_recording_is_not() {
    let test = test();
    test.choose("sound");
    test.align();
    let input = test.input().unwrap();
    test.install("spoken", generated());
    assert_eq!(test.input().as_ref(), Some(&input));
    let hash = test.install("another", recording());
    assert_eq!(test.input(), None);
    assert!(!test.finish(&input));
    test.library.drop_job(input.job, &one).unwrap();
    assert_eq!((test.copies().len(), test.library.jobs().unwrap().len()), (1, 0));
    // It may be the only copy.
    assert!(matches!(test.library.align(&[test.entry], &["other".into()], &one), Err(Error::OtherAudio)));
    assert_eq!(test.library.align(&[test.entry], &[hash], &one).unwrap(), 1);
    assert!(test.finish(&test.input().unwrap()));
}

#[test]
fn an_edit_of_the_text_or_only_of_its_directives_is_another_input() {
    let test = test();
    test.choose("sound");
    test.align();
    let input = test.input().unwrap();
    test.library.edit_now(test.entry, None, Some("{skip: \"0:05\"}\none two three"), false).unwrap();
    let skipped = test.input().unwrap();
    assert_eq!((skipped.job, &skipped.text), (input.job, &input.text));
    assert!(skipped != input && !test.finish(&input));
    test.library.edit_now(test.entry, None, Some("one two three four"), false).unwrap();
    assert!(!test.finish(&skipped) && test.finish(&test.input().unwrap()));
}

/// The recording that was to be replaced went, and the new one is still wanted.
#[test]
fn an_edit_that_costs_the_recording_leaves_the_job() {
    let test = test();
    let hash = test.install("old", recording());
    test.choose("sound");
    test.library.align(&[test.entry], &[hash], &one).unwrap();
    test.library.edit_now(test.entry, None, Some("else"), true).unwrap();
    assert_eq!(test.library.job(test.entry).unwrap().unwrap().kind, JobKind::Align);
    assert_eq!(test.input().unwrap().audio, None);
}

#[test]
fn directives_with_a_mistake_are_told_before_there_is_a_job() {
    let test = test();
    let wrong = test.library.new_entry(test.folder, "{skip: \"five\"}\none two");
    test.choose("sound");
    test.choose_for(wrong, "sound", "b.mp3");
    let error = test.library.align(&[test.entry, wrong], &[], &one).unwrap_err();
    assert!(matches!(&error, Error::Directives { .. }) && error.to_string().contains("five"), "{error}");
    let error = error.to_string();
    assert!(error.contains("“Entry”") && error.contains("line 1"), "{error}");
    assert!(test.library.jobs().unwrap().is_empty());
}

#[test]
fn a_script_has_every_word_at_its_place() {
    let test = test();
    let source =
        "{skip: \"0:05\"}\n{ignore: \"1:00-1:10\"}\nOne 𝛼 two.\n\n{unspoken}\nNot 𝛼 this.\n{endunspoken}\n\nThree.";
    let entry = test.library.new_entry(test.folder, source);
    let script = test.library.script(entry).unwrap().unwrap();
    let (identity, text) = test.library.text(entry).unwrap().unwrap();
    assert_eq!((script.skip, script.ignored, script.identity), (5.0, vec![60.0..70.0], identity));
    assert_eq!(script.text.encode_utf16().count(), text.encode_utf16().count());
    let at = |text: &str, word: &str| text[..text.find(word).unwrap()].encode_utf16().count();
    assert_eq!(at(&script.text, "Three"), at(&text, "Three"));
    assert!(text.contains("Not") && !script.text.contains("Not") && script.text.contains("One 𝛼 two."));
}

#[test]
fn a_launch_keeps_the_chosen_files_and_removes_the_others() {
    let test = test();
    test.choose("sound");
    test.align();
    std::fs::write(test.library.files.chosen.join("other.mp3"), "other").unwrap();
    let Test { library: Fixture { library, root }, entry, .. } = test;
    drop(library);
    let library = Library::open(root.path()).unwrap();
    let files: Vec<_> = std::fs::read_dir(&library.files.chosen).unwrap().collect();
    assert_eq!((files.len(), library.jobs().unwrap()[0].entry), (1, entry));
}

/// No library has to start over for what an earlier build stored.
#[test]
fn a_library_of_before_there_were_chosen_files_opens() {
    let test = test();
    test.library.generate(&[test.entry], voice(), &one).unwrap();
    let Test { library: Fixture { library, root }, entry, .. } = test;
    let sql = "DROP TABLE chosen_files; ALTER TABLE jobs DROP COLUMN chosen;
        ALTER TABLE entries ADD COLUMN audio_source TEXT NOT NULL DEFAULT '{}'";
    drop(library);
    rusqlite::Connection::open(root.path().join("library.sqlite")).unwrap().execute_batch(sql).unwrap();
    let library = Library::open(root.path()).unwrap();
    assert!(library.jobs().unwrap().is_empty());
    assert_eq!(library.generate(&[entry], voice(), &one).unwrap(), 1);
    let folder = library.entry(entry).unwrap().folder;
    library.add_entry(folder, "New".into(), "text", None).unwrap();
}

/// Another version of Koro can read other text out of the same source. Times in it would be stored as those of the old one.
#[test]
fn a_text_that_is_read_otherwise_now_has_no_script() {
    let test = test();
    let book = test.library.import(None).unwrap().folder;
    let chapter = test.library.entries(book).unwrap()[0].id;
    for entry in [test.entry, chapter] {
        assert!(test.library.script(entry).is_ok());
        test.library.change_record(entry, |entry: &mut EntryRecord| entry.text.version += 1);
        assert!(matches!(test.library.script(entry), Err(Error::OtherText)));
    }
}

#[test]
fn play_asks_once_and_repeats_nothing() {
    let test = test();
    let listen = || test.library.align_to_listen(test.entry, &one).unwrap();
    listen();
    assert_eq!(test.library.jobs().unwrap(), [], "there is no file");
    let other = test.library.new_entry(test.folder, "two");
    test.choose("sound");
    test.choose_for(other, "other", "b.mp3");
    test.library.align(&[other, test.entry], &[], &one).unwrap();
    let jobs = test.library.jobs().unwrap();
    listen();
    assert_eq!(test.library.jobs().unwrap(), jobs, "it is asked for already, and keeps its place");
    test.library.cancel_jobs(&[test.entry]).unwrap();
    listen();
    let input = test.input().unwrap();

    test.library.fail_job(input.job, Some(&input), JobFailure::OtherRecording, &one).unwrap();
    listen();
    assert_eq!(test.library.job(test.entry).unwrap().unwrap().failure, Some(JobFailure::OtherRecording));
    test.library.cancel_jobs(&[test.entry]).unwrap();
    test.install("recording", AudioOrigin::UserFile { name: "a.mp3".into() });
    listen();
    assert_eq!(test.library.job(test.entry).unwrap(), None, "nobody agreed to lose the recording");
}
