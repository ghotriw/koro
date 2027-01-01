//! The jobs that make audio, as the store keeps them: the tests of koro-swift's `AudioQueue` and `BookAudio` that need no work done.

use super::*;

struct Test {
    library: Fixture,
    book: Uuid,
    chapters: Vec<Uuid>,
}

fn voice(name: &str) -> Speech {
    Speech { voice: format!("phonon:{name}"), speed: 1.0 }
}

fn one(_: &str) -> String {
    "1".into()
}

fn two(_: &str) -> String {
    "2".into()
}

/// The import of a book without a voice.
fn silent(file: PathBuf) -> ImportRequest {
    ImportRequest { speech: None, ..request(file, None) }
}

/// A book of three chapters, which has no voice yet.
fn test() -> Test {
    let library = library();
    let book = library.import_book(silent(epub(library.root.path())), &Importing).unwrap().folder;
    let chapters = library.entries(book).unwrap().into_iter().map(|entry| entry.id).collect();
    Test { library, book, chapters }
}

impl Test {
    fn generate(&self, entries: &[Uuid]) -> u32 {
        self.library.generate(entries, voice("Anna"), &one).unwrap()
    }

    fn jobs(&self) -> Vec<(Uuid, JobKind)> {
        self.library.jobs().unwrap().into_iter().map(|job| (job.entry, job.kind)).collect()
    }

    fn order(&self) -> Vec<Uuid> {
        self.library.jobs().unwrap().into_iter().map(|job| job.entry).collect()
    }

    fn job(&self, entry: Uuid) -> Job {
        self.library.job(entry).unwrap().unwrap()
    }

    fn input(&self, entry: Uuid) -> Option<JobInput> {
        self.library.job_input(self.job(entry).id, &one).unwrap()
    }

    fn made(&self) -> Made {
        let file = self.library.place_to_make("one.m4a");
        std::fs::write(&file, "made").unwrap();
        Made { file, words: vec![word(0, 3, 0.0, 1.0)] }
    }

    fn speech(&self, entry: Uuid) -> Speech {
        let JobTask::Speak { speech, .. } = self.input(entry).unwrap().task else { panic!("it is no speech") };
        speech
    }

    fn finish(&self, input: &JobInput) -> bool {
        self.library.finish_job(input, self.made(), &one).unwrap()
    }

    /// Generated with this voice, by no job.
    fn install(&self, entry: Uuid, contents: &str, origin: AudioOrigin) {
        let (file, text) = (self.library.staged(contents), self.library.entry(entry).unwrap().text);
        self.library.install_audio(entry, NewAudio { file, origin, text, words: vec![word(0, 3, 0.0, 1.0)] }).unwrap();
    }

    fn spoken(&self, entry: Uuid, name: &str) {
        let origin = AudioOrigin::Generated { voice: voice(name).voice, speed: 1.0, model_version: "1".into() };
        self.install(entry, name, origin);
    }

    fn voice_of_book(&self) -> Option<Speech> {
        self.library.folder(self.book).unwrap().speech
    }
}

#[test]
fn a_finished_job_leaves_its_audio_and_goes() {
    let test = test();
    let chapter = test.chapters[0];
    assert_eq!(test.generate(&[chapter]), 1);
    assert_eq!(test.jobs(), [(chapter, JobKind::Create)]);
    let input = test.input(chapter).unwrap();
    assert_eq!((&input.audio, test.speech(chapter)), (&None, voice("Anna")));
    assert!(test.finish(&input));
    assert!(test.jobs().is_empty());
    let entry = test.library.entry(chapter).unwrap();
    assert!(matches!(entry.audio, AudioState::Here(_)));
    assert!(matches!(entry.audio_origin, Some(AudioOrigin::Generated { voice, .. }) if voice == "phonon:Anna"));
    assert!(!test.library.place_to_make("one.m4a").exists());
}

/// Later the voice of the app changes, and that of the book stays.
#[test]
fn a_book_without_a_voice_keeps_that_of_the_app_with_its_first_job() {
    let test = test();
    assert_eq!(test.voice_of_book(), None);
    test.generate(&test.chapters[..1]);
    assert_eq!(test.voice_of_book(), Some(voice("Anna")));
    test.library.generate(&test.chapters[1..2], voice("Teddy"), &one).unwrap();
    assert_eq!(test.voice_of_book(), Some(voice("Anna")));
    assert_eq!(test.speech(test.chapters[1]), voice("Anna"));
}

#[test]
fn generate_passes_over_what_needs_nothing() {
    let test = test();
    let [current, outdated, recorded] = test.chapters[..] else { panic!() };
    test.spoken(current, "Anna");
    test.spoken(outdated, "Teddy");
    test.install(recorded, "mine", recording());
    assert_eq!(test.generate(&test.chapters), 1);
    assert_eq!(test.jobs(), [(outdated, JobKind::Replace)]);

    test.library.cancel_jobs(&test.chapters).unwrap();
    // Audio that the user removed is no audio, whether it was outdated or not.
    test.library.remove_all_audio(&[current, outdated]);
    assert_eq!(test.generate(&test.chapters), 2);
    assert_eq!(test.jobs(), [(current, JobKind::Create), (outdated, JobKind::Create)]);
    assert!(test.finish(&test.input(current).unwrap()));
    assert!(matches!(test.library.entry(current).unwrap().audio, AudioState::Here(_)));

    let empty = test.library.new_entry(test.library.new_folder("Mine", None), "");
    assert_eq!(test.generate(&[empty, Uuid::new_v4()]), 0);
}

#[test]
fn what_plays_or_waits_for_its_turn_keeps_its_audio() {
    let test = test();
    let [first, second, outside] = test.chapters[..] else { panic!() };
    test.chapters.iter().for_each(|&entry| test.spoken(entry, "Teddy"));
    let can_remove_audio = |entry| {
        let audio = test.library.entry_audio(entry, &voice("Anna"), &one).unwrap().audio;
        let page = test.library.book_audio(test.book, &voice("Anna"), &one).unwrap();
        let row = page.chapters.iter().find(|row| row.entry.id == entry);
        assert!(row.is_none_or(|row| row.can_remove_audio == audio.can_remove_audio));
        audio.can_remove_audio
    };
    test.generate(&[first]);
    assert_eq!(test.chapters.iter().map(|&entry| can_remove_audio(entry)).collect::<Vec<_>>(), [false, true, true]);
    // One can have been deleted while they were on the screen.
    let mut agreed = test.library.agreed(&test.chapters);
    agreed.push(AgreedAudio { entry: Uuid::new_v4(), ..agreed[0].clone() });
    assert_eq!(test.library.remove_audio(&agreed, Some(second)).unwrap(), 1);
    assert_eq!(test.library.entry(outside).unwrap().audio, AudioState::None);
    assert!(can_remove_audio(second) && !can_remove_audio(outside));

    // A job that failed is not about to replace the audio, and can be tried again without it.
    let (job, input) = (test.job(first).id, test.input(first).unwrap());
    let failure = JobFailure::NoSpace { needed: 1 };
    assert!(test.library.fail_job(job, Some(&input), failure, &one).unwrap());
    assert!(can_remove_audio(first));
    assert_eq!(test.library.remove_all_audio(&[first]), 1);
    test.library.retry_job(first).unwrap();
    let input = test.input(first).unwrap();
    assert!(test.finish(&input));
    assert!(can_remove_audio(first));
}

#[test]
fn only_the_audio_screen_skips_empty_chapters() {
    let test = test();
    let library = &test.library;
    let first = test.chapters[0];
    library.change_record(first, |entry: &mut EntryRecord| entry.text_length = 0);
    let audio = library.book_audio(test.book, &voice("Anna"), &one).unwrap();
    assert_eq!(audio.chapters.len(), 1);
    assert_eq!(audio.chapters[0].entry.id, test.chapters[1]);
    let book = library.book(test.book).unwrap();
    assert_eq!(book.chapters[0].id, first);
    assert!(book.rows.iter().any(|row| row.chapter == Some(0)));
}

#[test]
fn the_screen_shows_what_each_chapter_has() {
    let test = test();
    test.spoken(test.chapters[0], "Teddy");
    test.generate(&test.chapters[1..]);
    let shown = |versions: Versions| {
        let page = test.library.book_audio(test.book, &voice("Teddy"), versions).unwrap();
        assert_eq!((page.title.as_str(), page.speech), ("Test Book", voice("Anna")));
        let chapters = page.chapters.into_iter();
        chapters.map(|it| (it.is_outdated, it.is_needed, it.job.is_some())).collect::<Vec<_>>()
    };
    // The third chapter is not in the flow of the book.
    assert_eq!(shown(&one), [(true, true, false), (false, true, true)]);
    test.library.cancel_jobs(&test.chapters).unwrap();
    test.spoken(test.chapters[1], "Anna");
    assert_eq!(shown(&one), [(true, true, false), (false, false, false)]);
    // Another model makes the rest outdated, and nothing is queued by itself.
    assert_eq!(shown(&two), [(true, true, false), (true, true, false)]);
    assert!(test.jobs().is_empty());
}

#[test]
fn the_voice_of_the_app_is_shown_for_a_book_without_one() {
    let test = test();
    test.spoken(test.chapters[0], "Teddy");
    let page = test.library.book_audio(test.book, &voice("Teddy"), &one).unwrap();
    assert_eq!((page.speech, page.chapters[0].is_outdated), (voice("Teddy"), false));
    assert_eq!(test.voice_of_book(), None);
}

#[test]
fn an_entry_has_one_job_which_is_raised() {
    let test = test();
    test.generate(&test.chapters);
    let before = test.job(test.chapters[2]);
    test.generate(&test.chapters[2..]);
    assert_eq!(test.job(test.chapters[2]), Job { is_single: true, ..before });
    assert_eq!(test.order(), [test.chapters[2], test.chapters[0], test.chapters[1]]);
    // Asked for with others again, it is lowered no more.
    test.generate(&test.chapters);
    assert_eq!(test.order(), [test.chapters[2], test.chapters[0], test.chapters[1]]);
}

#[test]
fn chapters_go_in_the_order_of_their_book_and_the_first_book_first() {
    let test = test();
    let other = library_book(&test.library);
    test.generate(&[test.chapters[2], test.chapters[1]]);
    test.generate(&other);
    test.generate(&test.chapters);
    let expected: Vec<_> = test.chapters.iter().chain(&other).copied().collect();
    assert_eq!(test.order(), expected);
    // One that was asked for by itself does not bring its book forward.
    test.generate(&other[1..2]);
    assert_eq!(test.order()[..2], [other[1], test.chapters[0]]);
}

/// Another book with the same chapters.
fn library_book(library: &Fixture) -> Vec<Uuid> {
    let folder = library.root.path().join("other");
    std::fs::create_dir(&folder).unwrap();
    let book = library.import_book(silent(epub_with(&folder, "<p>More.</p>")), &Importing).unwrap().folder;
    library.entries(book).unwrap().into_iter().map(|entry| entry.id).collect()
}

#[test]
fn a_job_is_not_needed_once_the_entry_has_other_audio() {
    for is_there in [false, true] {
        let test = test();
        let chapter = test.chapters[0];
        if is_there {
            test.spoken(chapter, "Teddy");
        }
        test.library.generate_again(chapter, voice("Anna"), None, &one).unwrap();
        let input = test.input(chapter).unwrap();
        // As a sync brings it.
        test.spoken(chapter, "Clara");
        assert_eq!(test.input(chapter), None);
        assert!(!test.finish(&input));
        test.library.drop_job(input.job, &one).unwrap();
        assert!(test.jobs().is_empty());
        let entry = test.library.entry(chapter).unwrap();
        assert!(matches!(entry.audio_origin, Some(AudioOrigin::Generated { voice, .. }) if voice == "phonon:Clara"));
    }
}

#[test]
fn a_replacement_is_not_needed_once_the_audio_is_current() {
    let test = test();
    let chapter = test.chapters[0];
    test.library.set_speech(test.book, voice("Anna")).unwrap();
    test.spoken(chapter, "Teddy");
    test.generate(&[chapter]);
    assert!(test.input(chapter).is_some());
    test.library.set_speech(test.book, voice("Teddy")).unwrap();
    assert_eq!(test.input(chapter), None);
    // "Generate Again" is about the audio and not about its age.
    test.library.cancel_jobs(&[chapter]).unwrap();
    test.library.generate_again(chapter, voice("Anna"), None, &one).unwrap();
    assert_eq!(test.jobs(), [(chapter, JobKind::Regenerate)]);
    assert_eq!(test.speech(chapter), voice("Teddy"));
}

#[test]
fn what_was_made_for_another_text_voice_model_or_job_is_not_installed() {
    let test = test();
    let entry = test.library.new_entry(test.library.new_folder("Mine", None), "one two three");
    let chapter = test.chapters[0];
    let files = test.library.file_names().len();

    test.generate(&[entry]);
    let input = test.input(entry).unwrap();
    test.library.edit_now(entry, None, Some("another text"), false).unwrap();
    assert!(!test.finish(&input));
    assert_eq!(test.jobs(), [(entry, JobKind::Create)], "it is made of the new text");
    assert_ne!(test.input(entry).unwrap().text, input.text);
    test.library.cancel_jobs(&[entry]).unwrap();

    test.generate(&[chapter]);
    let input = test.input(chapter).unwrap();
    test.library.set_speech(test.book, voice("Teddy")).unwrap();
    assert!(!test.finish(&input));
    let input = test.input(chapter).unwrap();
    assert!(!test.library.finish_job(&input, test.made(), &two).unwrap());

    // Cancelled, and asked for again.
    test.library.cancel_jobs(&[chapter]).unwrap();
    assert!(!test.finish(&input));
    test.generate(&[chapter]);
    assert!(!test.finish(&input));
    assert_eq!(test.library.entry(chapter).unwrap().audio, AudioState::None);
    // Only what was made is left, for whoever made it to remove.
    assert_eq!(test.library.file_names().len(), files + 1);
    assert!(test.finish(&test.input(chapter).unwrap()));
}

/// The one of the app can change, and the audio does not become outdated.
#[test]
fn an_entry_outside_a_book_is_spoken_as_it_was_asked_for() {
    let test = test();
    let entry = test.library.new_entry(test.library.new_folder("Mine", None), "one two three");
    let slow = Speech { speed: 0.9, ..voice("Clara") };
    test.library.generate_again(entry, slow.clone(), None, &one).unwrap();
    assert_eq!(test.speech(entry), slow);
    // Asked for with another voice it is another job.
    let first = test.job(entry).id;
    test.library.generate_again(entry, voice("Clara"), None, &one).unwrap();
    assert_ne!(test.job(entry).id, first);
    assert!(test.finish(&test.input(entry).unwrap()));
    test.library.generate_again(entry, slow, None, &one).unwrap();
    assert_eq!(test.jobs(), [(entry, JobKind::Regenerate)]);
}

#[test]
fn a_failed_job_waits_for_the_user() {
    let test = test();
    let chapter = test.chapters[0];
    test.generate(&[chapter]);
    let job = test.job(chapter).id;
    let failure = JobFailure::NoSpace { needed: 10 };
    test.library.fail_job(job, None, failure.clone(), &one).unwrap();
    assert_eq!(test.job(chapter).failure, Some(failure));
    assert_eq!(test.input(chapter), None);
    test.library.drop_job(job, &one).unwrap();
    test.library.retry_job(chapter).unwrap();
    assert_eq!((test.job(chapter).id, test.job(chapter).failure), (job, None));
    assert!(test.input(chapter).is_some());
    // Asked for again it is a new one.
    test.library.fail_job(job, None, JobFailure::NothingToSay, &one).unwrap();
    test.generate(&[chapter]);
    assert!(test.job(chapter).id != job && test.input(chapter).is_some());
    // The failure of a job that is gone is nobody's.
    test.library.fail_job(job, None, JobFailure::NothingToSay, &one).unwrap();
    assert_eq!(test.job(chapter).failure, None);
}

#[test]
fn a_deleted_entry_or_book_takes_its_jobs_along() {
    let test = test();
    let entry = test.library.new_entry(test.library.new_folder("Mine", None), "one two three");
    test.generate(&[entry]);
    let input = test.input(entry).unwrap();
    test.generate(&test.chapters);
    let recorder = recorder(&test.library);
    test.library.delete_entry(entry).unwrap();
    assert_eq!(recorder.0.lock().unwrap().last().unwrap().jobs, [entry].into());
    assert_eq!(test.order(), test.chapters);
    assert!(!test.finish(&input));
    test.library.delete_folder(test.book, test.library.folder(test.book).unwrap().members).unwrap();
    assert!(test.jobs().is_empty());
}

#[test]
fn a_launch_keeps_the_jobs_and_removes_what_was_half_made() {
    let test = test();
    test.generate(&test.chapters);
    std::fs::write(test.library.place_to_make("half.m4a"), "half").unwrap();
    let Fixture { library, root } = test.library;
    let before = library.jobs().unwrap();
    drop(library);
    let library = Library::open(root.path()).unwrap();
    assert_eq!(library.jobs().unwrap(), before);
    assert!(!library.place_to_make("half.m4a").exists());
    assert!(library.place_to_make("").exists());
}

/// It is only a table more, so no library has to start over for it.
#[test]
fn a_library_of_before_there_were_jobs_opens() {
    let test = test();
    let Fixture { library, root } = test.library;
    library.writer.lock().unwrap().execute_batch("DROP TABLE jobs").unwrap();
    drop(library);
    let library = Library::open(root.path()).unwrap();
    assert!(library.jobs().unwrap().is_empty());
    assert_eq!(library.generate(&test.chapters, voice("Anna"), &one).unwrap(), 3);
}

#[test]
fn a_change_of_a_job_is_told() {
    let test = test();
    let chapter = test.chapters[0];
    test.library.set_speech(test.book, voice("Anna")).unwrap();
    let recorder = recorder(&test.library);
    let told = || recorder.0.lock().unwrap().pop();
    let changes = Some(Changes { jobs: [chapter].into(), ..Changes::default() });
    test.generate(&[chapter]);
    assert_eq!(told(), changes);
    let job = test.job(chapter).id;
    test.library.fail_job(job, None, JobFailure::NothingToSay, &one).unwrap();
    assert_eq!(told(), changes);
    test.library.retry_job(chapter).unwrap();
    assert_eq!(told(), changes);
    test.library.cancel_jobs(&[chapter]).unwrap();
    assert_eq!(told(), changes);
    test.library.cancel_jobs(&[chapter]).unwrap();
    assert_eq!(told(), None);
}

#[test]
fn the_pace_is_the_median_of_what_was_made() {
    let test = test();
    assert_eq!(test.library.speech_pace().unwrap(), None);
    // "One Local1 and far7…" of one byte: 1/6000 of a second.
    test.spoken(test.chapters[0], "A");
    let length = f64::from(test.library.entry(test.chapters[0]).unwrap().text_length);
    assert_eq!(test.library.speech_pace().unwrap(), Some(length * 6000.0));
    test.install(test.chapters[1], "a recording", recording());
    assert_eq!(test.library.speech_pace().unwrap(), Some(length * 6000.0));
}

/// What was asked for is made, of the new text.
#[test]
fn an_edit_that_costs_the_audio_leaves_the_job() {
    let test = test();
    let entry = test.library.new_entry(test.library.new_folder("Mine", None), "one two three");
    test.spoken(entry, "Anna");
    test.library.generate_again(entry, voice("Clara"), None, &one).unwrap();
    test.library.edit_now(entry, None, Some("another text"), false).unwrap();
    assert_eq!(test.jobs(), [(entry, JobKind::Create)]);
    assert_eq!(test.speech(entry), voice("Clara"));
}

/// It may be the only copy, and the user has agreed to lose another one.
#[test]
fn a_recording_nobody_agreed_to_lose_is_not_replaced() {
    let test = test();
    let chapter = test.chapters[0];
    let again = |agreed: Option<&str>| test.library.generate_again(chapter, voice("Anna"), agreed, &one);
    test.install(chapter, "first", recording());
    let first = test.library.entry(chapter).unwrap().audio_hash.unwrap();
    test.install(chapter, "second", recording());
    for agreed in [None, Some(first.as_str())] {
        assert!(matches!(again(agreed), Err(Error::OtherAudio)));
    }
    assert!(test.jobs().is_empty());
    let second = test.library.entry(chapter).unwrap().audio_hash.unwrap();
    again(Some(&second)).unwrap();
    assert!(test.finish(&test.input(chapter).unwrap()));
    // Speech can be made again.
    again(None).unwrap();
}

#[test]
fn a_book_is_finished_before_the_next_one_also_when_it_was_asked_for_in_parts() {
    let test = test();
    let other = library_book(&test.library);
    test.generate(&test.chapters[..2]);
    test.generate(&other[..2]);
    test.generate(&test.chapters[1..]);
    for chapter in &test.chapters {
        assert_eq!(test.order()[0], *chapter);
        assert!(test.finish(&test.input(*chapter).unwrap()));
    }
    assert_eq!(test.order(), other[..2]);
    // It has none left, so it comes after the others.
    test.library.set_speech(test.book, voice("Teddy")).unwrap();
    test.generate(&test.chapters[..2]);
    assert_eq!(test.order()[..2], other[..2]);
}

#[test]
fn a_book_gets_no_voice_while_there_is_nothing_to_speak() {
    let test = test();
    test.install(test.chapters[0], "mine", recording());
    assert_eq!(test.generate(&test.chapters[..1]), 0);
    assert_eq!(test.voice_of_book(), None);
}

/// The user chose the file that was made here as a recording of their own.
#[test]
fn a_recording_with_the_bytes_of_the_speech_is_not_replaced() {
    let test = test();
    let chapter = test.chapters[0];
    test.spoken(chapter, "Anna");
    test.library.generate_again(chapter, voice("Anna"), None, &one).unwrap();
    test.install(chapter, "Anna", recording());
    assert_eq!(test.input(chapter), None);
}

/// Phonon has a speed of 0.91, and speeds are kept in steps of 0.05.
#[test]
fn the_screen_and_the_jobs_know_one_speed() {
    let test = test();
    let app = Speech { speed: 0.91, ..voice("Anna") };
    test.library.generate(&test.chapters[..1], app.clone(), &one).unwrap();
    assert!(test.finish(&test.input(test.chapters[0]).unwrap()));
    // As a book that has no voice of its own yet, from another device.
    test.library.change_record(test.book, |book: &mut FolderRecord| book.speech = None);
    let page = test.library.book_audio(test.book, &app, &one).unwrap();
    assert_eq!((page.speech.speed, page.chapters[0].is_outdated), (0.9, false));
}

#[test]
fn the_audio_of_an_entry_is_shown_with_its_job_and_its_voice() {
    let test = test();
    let entry = test.library.new_entry(test.library.new_folder("Mine", None), "one two three");
    let shown = |id: Uuid| test.library.entry_audio(id, &voice("Teddy"), &one).unwrap();
    // Outside a book: the voice of the app, then that of its job, and it does not become outdated.
    assert_eq!((shown(entry).speech, shown(entry).is_in_book), (voice("Teddy"), false));
    test.library.generate_again(entry, voice("Clara"), None, &one).unwrap();
    assert_eq!(shown(entry).speech, voice("Clara"));
    assert_eq!(shown(entry).audio.job.unwrap().voice, Some(voice("Clara").voice));
    assert!(test.finish(&test.input(entry).unwrap()));
    let made = shown(entry);
    assert_eq!((made.audio.job, made.audio.is_outdated), (None, false));

    // The third chapter is read on its own, with the voice of its book.
    let chapter = test.chapters[2];
    test.library.set_speech(test.book, voice("Anna")).unwrap();
    test.spoken(chapter, "Clara");
    let made = shown(chapter);
    assert_eq!((made.speech, made.is_in_book, made.audio.is_outdated), (voice("Anna"), true, true));
}

/// Else the last chapter of a book would interrupt another book.
#[test]
fn the_rest_of_a_book_is_no_single_chapter() {
    let test = test();
    test.spoken(test.chapters[0], "Anna");
    test.spoken(test.chapters[1], "Anna");
    assert_eq!(test.generate(&test.chapters), 1);
    assert!(!test.job(test.chapters[2]).is_single);
}
