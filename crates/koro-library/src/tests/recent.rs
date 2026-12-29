//! What the user did is known at once and stored by the next change.

use super::*;
use crate::position::Position;

/// An entry with audio "A" of three words, a second each.
struct Noted {
    library: Fixture,
    folder: Uuid,
    entry: Uuid,
    text: TextIdentity,
}

fn noted() -> Noted {
    let library = library();
    library.set_time(1_000);
    let folder = library.new_folder("Mine", None);
    let entry = library.new_entry(folder, "one two three");
    let text = library.entry(entry).unwrap().text;
    let test = Noted { library, folder, entry, text };
    test.install("A", 1.0).unwrap();
    test
}

impl std::ops::Deref for Noted {
    type Target = Fixture;
    fn deref(&self) -> &Fixture {
        &self.library
    }
}

impl Noted {
    fn install(&self, name: &str, pace: f64) -> Result<()> {
        let audio =
            NewAudio { file: self.staged(name), origin: generated(), text: self.text.clone(), words: timings(pace) };
        self.install_audio(self.entry, audio)
    }

    fn read_to(&self, offset: u32) {
        self.note(&[Progress::Read { entry: self.entry, offset, text: self.text.clone() }]).unwrap();
    }

    fn heard(&self, seconds: f64) {
        let audio = sha("A");
        self.note(&[Progress::Listened {
            entry: self.entry,
            audio,
            seconds,
            duration: None,
            place: None,
            moves_book: true,
        }])
        .unwrap();
    }

    fn place(&self) -> Option<u32> {
        self.library.entry(self.entry).unwrap().place
    }

    /// What the store has.
    fn stored(&self) -> Position {
        self.entry_record(self.entry).position()
    }

    fn stored_place(&self) -> Option<(u32, Time)> {
        self.stored().place.map(|place| (place.offset, place.at))
    }

    /// Another device's place, stored as a merge does it.
    fn arrives(&self, offset: u32, at: i64) {
        let text = self.text.clone();
        self.change(|change| {
            let mut record = entry(change, self.entry)?;
            let place = crate::position::Place { offset, text, at: Time(at) };
            let theirs = Position { place: Some(place), listened: None };
            let mut position = record.position();
            position.merge(&theirs, None);
            record.set_position(position);
            record.save(change)
        })
        .unwrap();
    }
}

#[test]
fn a_noted_place_is_where_everything_opens_and_stored_with_its_date() {
    let test = noted();
    test.set_time(2_000);
    test.read_to(4);
    assert_eq!((test.place(), test.stored_place()), (Some(4), None));
    assert_eq!(test.library.entries(test.folder).unwrap()[0].place, Some(4));
    assert_eq!(test.open_entry(test.entry, OpeningPlace::Saved).unwrap().place.unwrap().offset, 4);
    assert_eq!(test.start_time(test.entry).unwrap(), Some(1.0));
    test.heard(2.4);
    assert_eq!((test.place(), test.start_time(test.entry).unwrap()), (Some(8), Some(2.4)));
    assert_eq!(test.folder(test.folder).unwrap().last_activity_at, Time(2_000));

    // Within one millisecond the later one has a later date, and storing late changes none.
    test.set_time(9_000);
    test.store().unwrap();
    assert!(!test.has_notes());
    assert_eq!(test.stored_place(), Some((8, Time(2_001))));
    assert_eq!(test.stored().listened.unwrap().at, Time(2_001));
    assert_eq!(test.folder_record(test.folder).last_activity_at, Time(2_000));
    // With nothing to store nobody is told.
    let recorder = recorder(&test);
    test.store().unwrap();
    assert!(recorder.0.lock().unwrap().is_empty());
}

#[test]
fn a_book_opens_at_its_noted_place() {
    let library = library();
    let book = library.import(None).unwrap().folder;
    let chapters = library.entries(book).unwrap();
    let place = |chapter: usize, offset| ReadingPlace { entry: chapters[chapter].id, offset };
    let read = |chapter: usize, offset| Progress::Read {
        entry: chapters[chapter].id,
        offset,
        text: chapters[chapter].text.clone(),
    };
    library.note(&[read(1, 4)]).unwrap();
    let opened = || library.open_book(book, OpeningPlace::Saved).unwrap().place;
    assert_eq!(opened(), Some(place(1, 4)));
    let page = library.book(book).unwrap();
    assert_eq!((page.folder.reading_place, page.resumed), (Some(place(1, 4)), Some(1)));
    assert!(page.progress > 0.0);
    assert_eq!(library.folder_record(book).reading_place, None);

    // Playback comes to a chapter that was read before: the book is there, and the chapter keeps its place.
    let came = Progress::CameTo { entry: chapters[0].id, offset: u32::MAX, text: chapters[0].text.clone() };
    library.note(&[read(0, 2), read(1, 4), came]).unwrap();
    assert_eq!(opened(), Some(place(0, chapters[0].text_length)));
    assert_eq!(library.entry(chapters[0].id).unwrap().place, Some(2));
    // A chapter outside the flow holds no place of the book.
    library.note(&[read(2, 1)]).unwrap();
    library.store().unwrap();
    assert_eq!(opened(), Some(place(0, chapters[0].text_length)));
    assert_eq!(library.entry_record(chapters[2].id).position().place.unwrap().offset, 1);
}

/// A book of the user's with two chapters, the second one read to its fourth character.
fn own_book() -> (Fixture, Uuid, [Uuid; 2]) {
    let library = library();
    let book = library.new_folder("Book", None);
    let chapters = ["😀 one two", "three four"].map(|body| library.new_entry(book, body));
    library.change_record(book, |folder: &mut FolderRecord| folder.kind = FolderKind::Book);
    let text = library.entry(chapters[1]).unwrap().text;
    library.save_reading_place(chapters[1], 4, &text).unwrap();
    (library, book, chapters)
}

#[test]
fn playback_never_comes_to_the_inside_of_a_character() {
    let (library, book, [one, _]) = own_book();
    let Entry { text, text_length, .. } = library.entry(one).unwrap();
    for (offset, expected) in [(1, 0), (2, 2), (u32::MAX, text_length)] {
        library.note(&[Progress::CameTo { entry: one, offset, text: text.clone() }]).unwrap();
        assert_eq!(library.folder(book).unwrap().reading_place, Some(ReadingPlace { entry: one, offset: expected }));
    }
    // The end moves with its text.
    library.edit_now(one, None, Some("so 😀 one two"), false).unwrap();
    let Entry { text_length, .. } = library.entry(one).unwrap();
    library.note(&[Progress::CameTo { entry: one, offset: u32::MAX, text }]).unwrap();
    assert_eq!(library.folder(book).unwrap().reading_place, Some(ReadingPlace { entry: one, offset: text_length }));
}

/// The place the chapter has is no answer to one of a text that nobody knows.
#[test]
fn a_place_in_an_unknown_text_moves_nothing() {
    let (library, book, [one, two]) = own_book();
    let text = library.entry(one).unwrap().text;
    library.save_reading_place(one, 2, &text).unwrap();
    let text = library.entry(two).unwrap().text;
    library.save_reading_place(two, 6, &text).unwrap();
    let before = (library.entry_record(one), library.folder_record(book));
    let unknown = TextIdentity { version: 1, hash: "unknown".into() };
    let came = Progress::CameTo { entry: one, offset: 3, text: unknown.clone() };
    let read = Progress::Read { entry: one, offset: 3, text: unknown };
    for progress in [came, read] {
        assert!(matches!(library.note(&[progress]), Err(Error::OtherText)));
        assert!(!library.has_notes());
    }
    assert_eq!((library.entry_record(one), library.folder_record(book)), before);
}

/// Audio that a reader only tries moves its own place.
#[test]
fn a_preview_leaves_the_place_of_the_book() {
    let library = library();
    let book = library.import(None).unwrap().folder;
    let two = library.entries(book).unwrap()[1].clone();
    let words = vec![word(0, 3, 1.0, 2.0), word(4, 10, 2.0, 3.0)];
    let audio = NewAudio { file: library.staged("A"), origin: generated(), text: two.text, words };
    library.install_audio(two.id, audio).unwrap();
    let tried = Progress::Listened {
        entry: two.id,
        audio: sha("A"),
        seconds: 2.5,
        duration: None,
        place: None,
        moves_book: false,
    };
    library.note(&[tried]).unwrap();
    assert_eq!(library.folder(book).unwrap().reading_place, None);
    assert_eq!(library.entry(two.id).unwrap().place, Some(4));
}

#[test]
fn a_collection_resumes_at_what_was_noted_last() {
    let test = noted();
    let other = test.new_entry(test.folder, "other");
    let recorder = recorder(&test);
    test.note(&[Progress::Opened { entry: test.entry }, Progress::Opened { entry: other }]).unwrap();
    assert_eq!(test.folder(test.folder).unwrap().last_entry, Some(other));
    assert!(recorder.0.lock().unwrap().is_empty());
    test.store().unwrap();
    assert_eq!(test.folder_record(test.folder).last_entry.value, Some(other));
    // It is saved often, so it is told apart from everything else.
    let expected = Changes { folder_places: [test.folder].into(), ..Changes::default() };
    assert_eq!(*recorder.0.lock().unwrap(), [expected]);
}

#[test]
fn what_played_last_is_kept_for_the_next_launch_and_told_to_nobody() {
    let test = noted();
    test.note(&[Progress::Playing { entry: Some(test.entry) }]).unwrap();
    assert_eq!(test.playing_entry().unwrap(), Some(test.entry));
    let recorder = recorder(&test);
    test.store().unwrap();
    assert!(recorder.0.lock().unwrap().is_empty());
    assert!(!test.has_notes());
    assert_eq!(test.playing_entry().unwrap(), Some(test.entry));

    let Noted { library: Fixture { library, root }, entry, .. } = test;
    drop(library);
    let library = Library::open(root.path()).unwrap();
    assert_eq!(library.playing_entry().unwrap(), Some(entry));
    library.note(&[Progress::Playing { entry: None }]).unwrap();
    assert_eq!(library.playing_entry().unwrap(), None);
    library.note(&[Progress::Playing { entry: Some(entry) }]).unwrap();
    library.delete_entry(entry).unwrap();
    assert_eq!(library.playing_entry().unwrap(), None);
}

/// In the same transaction: the place is found with the audio and the text it was made for.
#[test]
fn every_change_stores_the_notes_first() {
    let test = noted();
    test.set_time(2_000);
    test.heard(2.4);
    test.install("B", 2.0).unwrap();
    assert_eq!(test.start_time(test.entry).unwrap(), Some(4.0));
    assert_eq!(test.stored_place(), Some((8, Time(2_000))));

    test.read_to(4);
    test.edit_now(test.entry, None, Some("so one two three"), false).unwrap();
    assert_eq!(test.stored_place(), Some((7, Time(2_001))));
    assert!(!test.has_notes());
}

#[test]
fn what_could_not_be_stored_is_kept_and_tried_again() {
    let test = noted();
    test.set_time(2_000);
    test.read_to(4);
    test.refuse_to_store(true);
    assert!(test.store().is_err());
    assert!(test.new_folder_fails());
    assert_eq!((test.place(), test.has_notes()), (Some(4), true));
    test.read_to(8);
    test.refuse_to_store(false);
    test.set_time(9_000);
    // By any change.
    test.new_folder("Other", None);
    assert_eq!((test.stored_place(), test.has_notes()), (Some((8, Time(2_001))), false));
}

impl Noted {
    fn new_folder_fails(&self) -> bool {
        self.add_folder(properties("Refused"), None, None).is_err()
    }
}

/// A change takes its time, and the user reads on.
#[test]
fn a_place_noted_during_a_change_stays() {
    let test = noted();
    test.read_to(4);
    test.change(|_| {
        test.read_to(8);
        Ok(())
    })
    .unwrap();
    assert_eq!((test.stored_place().unwrap().0, test.place()), (4, Some(8)));
    assert!(test.has_notes());
    test.store().unwrap();
    assert_eq!((test.stored_place().unwrap().0, test.has_notes()), (8, false));
}

#[test]
fn a_note_made_during_an_edit_moves_with_the_text() {
    let test = noted();
    test.set_time(2_000);
    test.change(|change| {
        test.read_to(8);
        let mut record = entry(change, test.entry)?;
        let edit = record.change_text(change, "so one two three", false)?.unwrap();
        change.edits.insert(test.entry, edit);
        record.save(change)
    })
    .unwrap();
    assert_eq!((test.place(), test.stored_place()), (Some(11), None));
    test.store().unwrap();
    assert_eq!(test.stored_place(), Some((11, Time(2_000))));

    // Without knowing the edit it means nothing.
    test.change(|change| {
        let text = test.library.entry(test.entry).unwrap().text;
        test.note(&[Progress::Read { entry: test.entry, offset: 3, text }]).unwrap();
        let mut record = entry(change, test.entry)?;
        record.change_text(change, "all is new", false)?;
        record.save(change)
    })
    .unwrap();
    let before = test.stored_place();
    test.store().unwrap();
    assert_eq!((test.stored_place(), test.has_notes()), (before, false));
}

/// The seconds go with their audio, and the place in the text stays.
#[test]
fn seconds_noted_while_the_audio_is_replaced_leave_their_place() {
    let test = noted();
    test.set_time(2_000);
    test.change(|change| {
        test.heard(1.5);
        let mut record = entry(change, test.entry)?;
        record.audio.as_mut().unwrap().hash = sha("B");
        record.set_words(change, &timings(2.0))?;
        record.save(change)
    })
    .unwrap();
    assert_eq!(test.start_time(test.entry).unwrap(), Some(2.0));
    test.store().unwrap();
    assert_eq!((test.stored_place(), test.stored().listened), (Some((4, Time(2_000))), None));
}

#[test]
fn a_note_of_what_is_gone_is_dropped() {
    let test = noted();
    test.change(|change| {
        test.read_to(4);
        change.execute("DELETE FROM folders", [])?;
        Ok(())
    })
    .unwrap();
    test.store().unwrap();
    assert!(!test.has_notes());
    let gone = test.note(&[Progress::Read { entry: test.entry, offset: 1, text: test.text.clone() }]);
    assert!(matches!(gone, Err(Error::EntryDeleted)));
}

#[test]
fn the_later_one_of_a_note_and_another_devices_place_holds() {
    let test = noted();
    test.set_time(2_000);
    test.read_to(4);
    test.refuse_to_store(true);
    assert!(test.store().is_err());
    test.refuse_to_store(false);
    test.arrives(8, 5_000);
    assert_eq!((test.place(), test.stored_place()), (Some(8), Some((8, Time(5_000)))));

    // A place that came while the note was made on an older one.
    let earlier = test.recent().clone();
    test.read_to(0);
    assert_eq!(test.place(), Some(0));
    let ours = std::mem::replace(&mut *test.recent(), earlier);
    test.arrives(4, 5_001);
    *test.recent() = ours;
    // Of one moment the one that is stored: every other device has it.
    assert_eq!(test.place(), Some(4));
    test.arrives(8, 9_000);
    test.store().unwrap();
    assert_eq!(test.stored_place(), Some((8, Time(9_000))));
}

/// Where the words of the audio stop before the text does, neither of the two says where the other is.
#[test]
fn reading_in_the_rest_without_times_keeps_the_seconds() {
    let test = noted();
    test.set_time(2_000);
    let (id, text) = (test.entry, test.library.entry(test.entry).unwrap().text);
    let audio = test.library.track(id).unwrap().unwrap().audio_hash.unwrap();
    let listened = |text| {
        let place = Some((8, text));
        Progress::Listened { entry: id, audio: audio.clone(), seconds: 0.5, duration: None, place, moves_book: true }
    };
    test.note(&[listened(text)]).unwrap();
    assert_eq!((test.place(), test.start_time(id).unwrap()), (Some(8), Some(0.5)));
    test.store().unwrap();
    assert_eq!((test.place(), test.start_time(id).unwrap()), (Some(8), Some(0.5)));
    let other = TextIdentity { version: 1, hash: "another text".into() };
    assert!(matches!(test.note(&[listened(other)]), Err(Error::OtherText)));
}

#[test]
fn an_entry_that_played_to_its_end_is_finished() {
    let test = noted();
    test.set_time(2_000);
    let (id, audio) = (test.entry, sha("A"));
    let ended =
        Progress::Listened { entry: id, audio, seconds: 3.0, duration: Some(3.0), place: None, moves_book: true };
    test.note(&[ended, Progress::Finished { entry: id }]).unwrap();
    let entry = test.library.entry(id).unwrap();
    assert_eq!((entry.place, entry.finished_at), (Some(13), Some(Time(2_000))));
    assert_eq!(test.start_time(id).unwrap(), Some(3.0));
    // What the user says later holds.
    test.set_finished(id, false).unwrap();
    assert_eq!(test.library.entry(id).unwrap().finished_at, None);
    test.store().unwrap();
    assert_eq!(test.entry_record(id).finished.value, None);
}

#[test]
fn of_several_notes_all_are_made_or_none() {
    let test = noted();
    let read = Progress::Read { entry: test.entry, offset: 4, text: test.text.clone() };
    let audio = sha("other");
    let other =
        Progress::Listened { entry: test.entry, audio, seconds: 1.0, duration: None, place: None, moves_book: true };
    assert!(matches!(test.note(&[read, other]), Err(Error::OtherAudio)));
    assert!(!test.has_notes());
}

/// Whether what the user does is stored at once, by a later change, or only noted for long shows nowhere.
#[test]
fn any_changes_between_a_note_and_the_store_show_and_store_the_same() {
    let start = std::env::var("KORO_SEED").map_or(0, |seed| seed.parse().unwrap());
    for seed in start..start + 40 {
        let (now, later) = (noted(), noted());
        let mut random = super::convergence::Random(seed);
        let mut done = vec![];
        for step in 0..12 {
            let (kind, value) = (random.below(8), random.below(12) as u32);
            let is_late = random.below(3) > 0;
            // The clock can stand still, or be set back.
            let time = 2_000 + random.below(4) as i64;
            done.push((kind, value, is_late));
            for test in [&now, &later] {
                test.set_time(time);
                let shown = test.library.entry(test.entry).unwrap();
                let (entry, text) = (test.entry, shown.text);
                let progress = match kind {
                    0 | 1 => Some(Progress::Read { entry, offset: value, text: text.clone() }),
                    2 | 3 => shown.audio_hash.map(|audio| {
                        let (seconds, duration) = (f64::from(value) * 0.3, Some(3.3));
                        Progress::Listened { entry, audio, seconds, duration, place: None, moves_book: true }
                    }),
                    4 => Some(Progress::Finished { entry }),
                    5 => {
                        let body = ["one two three", "so one two three", "one three", "all is new"][value as usize % 4];
                        test.edit_now(entry, None, Some(body), true).unwrap();
                        None
                    }
                    6 => {
                        let file = test.staged(&format!("audio {}", value % 3));
                        let words = vec![word(0, 3, 0.0, 1.0), word(4, 7, 1.0, 1.0 + f64::from(value))];
                        test.install_audio(entry, NewAudio { file, origin: generated(), text, words }).unwrap();
                        None
                    }
                    _ => {
                        test.set_finished(entry, value % 2 == 0).unwrap();
                        None
                    }
                };
                if let Some(progress) = progress {
                    test.note(&[progress]).unwrap();
                }
                if std::ptr::eq(test, &now) || !is_late {
                    test.store().unwrap();
                }
            }
            let shown = |test: &Noted| {
                let entry = test.library.entry(test.entry).unwrap();
                let folder = test.folder(test.folder).unwrap();
                (entry.place, entry.finished_at, test.start_time(test.entry).unwrap(), folder.last_activity_at)
            };
            assert_eq!(shown(&now), shown(&later), "seed {seed}, step {step}: {done:?}");
        }
        later.store().unwrap();
        let stored = |test: &Noted| (test.stored(), test.entry_record(test.entry).finished.0);
        assert_eq!(stored(&now), stored(&later), "seed {seed}: {done:?}");
    }
}
