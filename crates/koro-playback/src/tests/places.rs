//! Where the user is: what is noted, when, and what moves the sound.

use super::*;

/// The book paused at the second word of its first chapter, in the reader 1.
fn paused(chapters: &[Chapter]) -> Test {
    let mut test = book(chapters);
    test.open(1, 0);
    test.press_in(1, Button::Play);
    test.settle();
    test.press(Button::Seek(Target::Seconds(30.0)));
    test.press(Button::Pause);
    test.settle();
    test
}

#[test]
fn while_it_plays_the_place_is_noted_every_quarter_of_a_minute() {
    let mut test = book(&[Audio]);
    test.play(0);
    test.listen(14);
    assert_eq!(test.saved(0), 0.0);
    test.listen(1);
    assert_eq!((test.saved(0), test.book_place()), (15.0, Some((0, 0))));
    test.listen(14);
    assert_eq!(test.saved(0), 15.0);
    test.listen(1);
    assert_eq!((test.saved(0), test.book_place()), (30.0, Some((0, WORDS[1]))));
}

#[test]
fn a_pause_the_background_another_entry_and_quitting_note_the_place() {
    let ways: [fn(&mut Test); 4] = [
        |test| _ = test.press(Button::Pause),
        |test| _ = test.send(Event::WentToBackground),
        |test| _ = test.send(Event::Quitting),
        |test| test.play(1),
    ];
    for way in ways {
        let mut test = collection(&[Audio, Audio]);
        test.play(0);
        test.listen(7);
        way(&mut test);
        assert_eq!(test.saved(0), 7.0);
    }
}

#[test]
fn a_seek_notes_its_place_at_once() {
    let mut test = book(&[Audio, Audio]);
    test.play(0);
    test.press(Button::Seek(Target::Seconds(60.0)));
    assert_eq!((test.saved(0), test.book_place()), (60.0, Some((0, WORDS[2]))));
    test.press(Button::Seek(Target::Offset(WORDS[3])));
    assert_eq!((test.saved(0), test.book_place()), (75.0, Some((0, WORDS[3]))));
}

/// Noted again it would be the later one on every device.
#[test]
fn a_place_that_did_not_change_is_not_noted_again() {
    let mut test = collection(&[Audio, Audio]);
    test.play_at(0, 30.0, false);
    let at = test.library().whereabouts(test.entries[0]).unwrap();
    test.send(Event::WentToBackground);
    test.play(1);
    test.relaunch();
    test.open(1, 0);
    test.in_reader(1, ReaderEvent::Closed);
    test.send(Event::Quitting);
    assert_eq!(test.library().whereabouts(test.entries[0]).unwrap(), at);
}

/// The place was beyond the end, which nobody knew yet.
#[test]
fn a_place_beyond_the_end_is_noted_at_the_end_once_that_is_known() {
    let mut test = book(&[Audio, Audio]);
    test.start(0);
    test.press(Button::Pause);
    test.press(Button::Seek(Target::Seconds(150.0)));
    test.settle();
    assert_eq!((test.shown.seconds, test.saved(0)), (LENGTH, LENGTH));
    let at = test.library().whereabouts(test.entries[0]).unwrap();
    test.in_reader(100, ReaderEvent::ChapterOpened(test.place(1, 0)));
    assert_eq!(test.library().whereabouts(test.entries[0]).unwrap(), at);
}

// Reading.

#[test]
fn reading_on_a_pause_moves_the_sound_to_the_word() {
    let mut test = paused(&[Audio, Audio, Audio]);
    let loads = test.player.loads;
    test.read(1, 2, WORDS[2] + 1);
    test.settle();
    assert_eq!((test.held(), test.shown.seconds, &test.shown.state), (Some(2), 50.0, &State::Paused));
    assert_eq!((test.player.loads, test.has_mini_player()), (loads + 1, true));
    assert_eq!((test.book_place(), test.saved(2)), (Some((2, WORDS[2])), 50.0));
    // The text is there already.
    assert_eq!((&test.reader(1).go, test.reader(1).follows), (&None, false));
    // The place in the first chapter is still the one of its pause.
    assert_eq!(test.saved(0), 30.0);
}

#[test]
fn reading_inside_the_word_of_the_pause_keeps_the_exact_seconds() {
    for from in [Source::Reader(1), Source::System] {
        let mut test = paused(&[Audio, Audio]);
        test.read(1, 0, WORDS[1] + 2);
        assert_eq!(test.shown.seconds, 30.0);
        test.press_at(from, Button::Play);
        assert_eq!((test.shown.seconds, test.shown.is_wanted), (30.0, true));
    }
}

#[test]
fn reading_while_the_book_plays_changes_nothing() {
    let mut test = paused(&[Audio, Audio]);
    test.press(Button::Play);
    test.read(1, 1, WORDS[2]);
    test.in_reader(1, ReaderEvent::PlaceChosen(test.place(1, WORDS[2])));
    assert_eq!((test.held(), test.shown.seconds, test.shown.is_wanted), (Some(0), 30.0, true));
    assert_eq!((test.book_place(), test.entry(1).place), (Some((0, WORDS[1])), None));
    assert!(test.reader(1).follows);
}

#[test]
fn play_starts_at_the_place_that_was_read_to_from_every_control() {
    for from in [Source::Reader(1), Source::MiniPlayer, Source::System] {
        for chapter in [0, 1] {
            let mut test = paused(&[Audio, Audio]);
            test.read(1, chapter, WORDS[3] + 1);
            test.press_at(from, Button::Play);
            assert_eq!((test.held(), test.shown.seconds), (Some(chapter), 75.0));
        }
    }
}

#[test]
fn next_counts_from_the_chapter_that_was_read_to() {
    let mut test = paused(&[Audio, Audio, Audio]);
    test.read(1, 1, 0);
    assert!(test.shown.can_go_previous && test.shown.can_go_next);
    test.press_in(1, Button::Next);
    assert_eq!((test.held(), test.book_place(), test.shown.is_wanted), (Some(2), Some((2, 0)), false));

    // Before the chapter is loaded its text says how far the user is.
    let mut test = paused(&[Audio, Audio, Audio]);
    test.read(1, 1, WORDS[2]);
    assert_eq!(test.shown.duration, None);
    test.press_in(1, Button::Next);
    assert!(test.shown.question.is_some());
}

#[test]
fn reading_another_text_leaves_the_player_alone() {
    for playing in [true, false] {
        let mut test = collection(&[Audio, Audio]);
        test.play_at(0, 30.0, playing);
        test.open(1, 1);
        test.read(1, 1, WORDS[2]);
        assert_eq!((test.held(), test.shown.is_wanted, test.player.loads), (Some(0), playing, 1));
        assert_eq!((test.entry(1).place, test.reader(1).seconds), (Some(WORDS[2]), 50.0));
        assert!(!test.reader(1).controls_sound);
        test.press_in(1, Button::Play);
        assert_eq!((test.held(), test.shown.seconds, test.shown.is_wanted), (Some(1), 50.0, true));
    }
}

#[test]
fn reading_without_playing_makes_no_mini_player() {
    let mut test = book(&[Audio, Audio]);
    test.open(1, 0);
    test.settle();
    test.read(1, 1, WORDS[1]);
    assert_eq!((test.held(), test.has_mini_player()), (Some(1), false));
    assert_eq!((test.book_place(), test.library().playing_entry().unwrap()), (Some((1, WORDS[1])), None));
    test.in_reader(1, ReaderEvent::Closed);
    assert_eq!(test.shown.state, State::Idle);
}

#[test]
fn reading_on_into_a_chapter_without_audio_waits_there_until_play() {
    let mut test = paused(&[Audio, Silent]);
    test.read(1, 1, 11);
    assert_eq!((test.held(), test.has_mini_player(), test.shown.is_wanted), (Some(1), true, false));
    assert_eq!((test.shown.share, test.book_place()), (0.5, Some((1, 11))));
    test.relaunch();
    assert_eq!((test.held(), test.shown.share), (Some(1), 0.5));
    // Its audio comes: the place stays.
    test.install(test.entries[1], 1.0);
    test.tell();
    assert_eq!((test.shown.seconds, test.shown.is_wanted), (50.0, false));
}

/// A place that opening alone wrote would be the newest on every device.
#[test]
fn a_chapter_opened_from_the_contents_is_noted_only_once_the_user_reads_or_plays() {
    for (chapter, plays) in [(0, true), (1, true), (0, false), (1, false)] {
        let mut test = paused(&[Audio, Audio]);
        let at = |test: &Test| [0, 1].map(|index| test.library().whereabouts(test.entries[index]).unwrap());
        let before = at(&test);
        test.in_reader(1, ReaderEvent::ChapterOpened(test.place(chapter, 0)));
        test.settle();
        assert_eq!((test.held(), test.shown.seconds, test.reader(1).seconds), (Some(chapter), 0.0, 0.0));
        test.send(Event::WentToBackground);
        assert_eq!(at(&test), before);
        if plays {
            test.press_in(1, Button::Play)
        } else {
            test.in_reader(1, ReaderEvent::ReadTo(test.place(chapter, 3)))
        };
        assert_eq!((test.book_place(), test.saved(chapter)), (Some((chapter, 0)), 0.0));
    }
}

#[test]
fn a_section_of_a_chapter_opens_there() {
    let mut test = paused(&[Audio, Audio]);
    test.in_reader(1, ReaderEvent::ChapterOpened(test.place(1, WORDS[2])));
    test.press_in(1, Button::Play);
    assert_eq!((test.held(), test.shown.seconds, test.book_place()), (Some(1), 50.0, Some((1, WORDS[2]))));
}

#[test]
fn opening_is_no_activity_and_reading_and_playing_are() {
    for mut test in [book(&[Audio, Audio]), collection(&[Audio, Audio])] {
        let active = |test: &Test| test.library().folder(test.folder).unwrap().last_activity_at;
        let added = active(&test);
        let wait = || std::thread::sleep(std::time::Duration::from_millis(3));
        wait();
        test.open(1, 1);
        test.settle();
        test.in_reader(1, ReaderEvent::ChapterOpened(test.place(1, 0)));
        test.send(Event::WentToBackground);
        assert_eq!(active(&test), added);
        test.read(1, 1, 6);
        let read = active(&test);
        assert!(read > added);
        wait();
        test.press_in(1, Button::Play);
        assert!(active(&test) > read);
    }
}

#[test]
fn a_collection_resumes_at_what_plays_and_else_at_what_was_opened() {
    let mut test = collection(&[Audio, Audio, Audio]);
    let last = |test: &Test| test.library().folder(test.folder).unwrap().last_entry.unwrap();
    test.open(1, 1);
    assert_eq!(last(&test), test.entries[1]);
    test.play(0);
    test.open(2, 2);
    assert_eq!(last(&test), test.entries[0]);
    // Another folder that plays says nothing about this one.
    let other = test.new_folder("Other");
    test.library().move_entry(test.entries[0], other).unwrap();
    test.tell();
    test.open(3, 2);
    assert_eq!(last(&test), test.entries[2]);
}

#[test]
fn a_book_that_does_not_play_is_not_held_by_another_one() {
    let mut test = collection(&[Audio]);
    test.play(0);
    test.add_book(&[Audio, Audio]);
    test.open(1, 0);
    test.read(1, 1, WORDS[1]);
    assert_eq!(test.book_place(), Some((1, WORDS[1])));
    assert!(test.shown.is_wanted);
}

// Places from another device.

#[test]
fn a_place_from_another_device_moves_the_paused_sound() {
    let mut test = collection(&[Audio]);
    test.play_at(0, 30.0, false);
    test.arrive(0, WORDS[3], Some(80.0), 60_000);
    let at = test.library().whereabouts(test.entries[0]).unwrap();
    test.tell();
    assert_eq!((test.shown.seconds, &test.shown.state), (80.0, &State::Paused));
    // It is not noted here again, by whatever comes.
    test.press(Button::Pause);
    test.send(Event::WentToBackground);
    assert_eq!(test.library().whereabouts(test.entries[0]).unwrap(), at);
}

#[test]
fn a_place_from_another_device_does_not_move_sound_that_plays_and_the_pause_is_later() {
    for listened in [0, 5] {
        let mut test = book(&[Audio, Audio]);
        test.play_at(0, 30.0, true);
        test.arrive(1, WORDS[3], None, 60_000);
        test.arrive(0, WORDS[3], Some(80.0), 61_000);
        test.tell();
        assert_eq!((test.shown.seconds, test.shown.is_wanted), (30.0, true));
        test.listen(listened);
        // However little was heard since.
        test.press(Button::Pause);
        let seconds = 30.0 + f64::from(listened);
        assert_eq!((test.saved(0), test.book_place()), (seconds, Some((0, WORDS[1]))));
        test.tell();
        assert_eq!(test.shown.seconds, seconds);
    }
}

#[test]
fn the_place_of_a_book_from_another_device_moves_the_paused_book_and_its_readers() {
    let mut test = paused(&[Audio, Audio, Silent, Audio]);
    let active = test.library().folder(test.folder).unwrap().last_activity_at;
    for (index, offset, seconds) in [(1, WORDS[2], 50.0), (2, WORDS[2], 0.0), (3, WORDS[1], 25.0)] {
        let before = test.reader(1).go.as_ref().map(|go| go.number);
        test.arrive(index, offset, None, 60_000 * (index as i64 + 1));
        test.tell();
        test.settle();
        assert_eq!((test.held(), test.shown.seconds, test.shown.is_wanted), (Some(index), seconds, false));
        let go = test.reader(1).go.clone().unwrap();
        assert_eq!((Some(go.number) > before, go.place), (true, test.place(index, offset)));
        assert_eq!(test.library().playing_entry().unwrap(), Some(test.entries[index]));
        // It was read there and not here.
        test.send(Event::WentToBackground);
        assert_eq!(test.library().folder(test.folder).unwrap().last_activity_at, active);
    }
    // The end of a chapter is where listening ended there, and no place to play from.
    test.arrive(0, END, None, 600_000);
    test.tell();
    assert_eq!(test.held(), Some(3));
}

#[test]
fn the_exact_seconds_come_with_the_place() {
    let mut test = paused(&[Audio, Audio]);
    test.arrive(1, WORDS[2], Some(61.5), 60_000);
    test.tell();
    assert_eq!((test.held(), test.shown.seconds), (Some(1), 61.5));
}

/// The app tells of reading first, and then of the change.
#[test]
fn what_the_user_reads_is_later_than_what_came_meanwhile() {
    let mut test = paused(&[Audio]);
    test.arrive(0, WORDS[2], Some(55.0), 60_000);
    test.read(1, 0, WORDS[3]);
    test.tell();
    assert_eq!((test.shown.seconds, test.saved(0), test.book_place()), (75.0, 75.0, Some((0, WORDS[3]))));
    assert_eq!(test.reader(1).go, None);
}

// Notes that wait.

#[test]
fn a_place_that_could_not_be_stored_is_where_a_reader_opens() {
    let mut test = book(&[Audio, Audio]);
    test.stores = false;
    test.play(0);
    test.listen(30);
    test.press(Button::Pause);
    assert!(test.library().has_notes());
    let opened = test.library().open_book(test.folder, OpeningPlace::Saved).unwrap().place.unwrap();
    assert_eq!((opened.entry, opened.offset), (test.entries[0], WORDS[1]));
    test.library().store().unwrap();
    assert_eq!((test.saved(0), test.book_place()), (30.0, Some((0, WORDS[1]))));
}

/// `store` waits for a long import, or the disk is full.
#[test]
fn times_do_not_ask_to_store_again_and_again() {
    let mut test = book(&[Audio]);
    test.stores = false;
    test.play(0);
    test.library().store().unwrap();
    let mut asked = vec![];
    for second in 1..=40 {
        test.now += 1_000;
        let number = test.player.sound.as_ref().unwrap().number;
        let report = Report::Time(f64::from(second));
        if test.machine.handle(Event::Sound { number, report }, test.now, &test.shelf).stores {
            asked.push(second);
        }
    }
    assert_eq!(asked, [15, 30]);
    assert!(test.machine.handle(Event::CameToFront, test.now, &test.shelf).stores);
}

/// The words of a recording can stop before the text does. koro-swift put the place back to the last one.
#[test]
fn reading_on_beyond_the_last_word_with_a_time_keeps_the_place() {
    let mut test = book(&[Audio, Audio]);
    test.install_words(test.entries[0], even_words(1.0)[..2].to_vec());
    test.tell();
    test.play_at(0, 30.0, false);
    for offset in [WORDS[2], WORDS[3]] {
        test.read(100, 0, offset);
        assert_eq!((test.entry(0).place, test.book_place()), (Some(offset), Some((0, offset))));
    }
    test.send(Event::WentToBackground);
    test.in_reader(100, ReaderEvent::ChapterOpened(test.place(1, 0)));
    assert_eq!((test.entry(0).place, test.book_place()), (Some(WORDS[3]), Some((0, WORDS[3]))));
}

/// The end maps to the last word, but it is not spoken any more.
#[test]
fn a_place_in_the_last_word_is_chosen_after_the_end() {
    for is_known_to_end in [true, false] {
        let mut test = book(&[Audio]);
        let words = even_words(1.0);
        let count = if is_known_to_end { 4 } else { 3 };
        test.install_words(test.entries[0], words[..count].to_vec());
        test.tell();
        test.play(0);
        test.end();
        assert_eq!(test.shown.state, State::Finished);
        let last = words[count - 1];
        test.in_reader(100, ReaderEvent::PlaceChosen(test.place(0, last.start_offset + 1)));
        assert_eq!((&test.shown.state, test.shown.seconds), (&State::Paused, last.start));
        test.press_in(100, Button::Play);
        assert_eq!((test.shown.seconds, test.shown.is_wanted), (last.start, true));
    }
}

#[test]
fn a_seek_in_the_text_of_a_chapter_that_waits_is_where_its_audio_starts() {
    for playing in [true, false] {
        let mut test = book(&[Audio, Silent]);
        test.play(0);
        test.end();
        if !playing {
            test.press(Button::Pause);
        }
        test.press(Button::Seek(Target::Offset(WORDS[2])));
        assert_eq!((test.shown.share, test.shown.is_wanted), (0.5, playing));
        assert_eq!((test.entry(1).place, test.book_place()), (Some(WORDS[2]), Some((1, WORDS[2]))));
        test.install(test.entries[1], 1.0);
        test.tell();
        assert_eq!((test.shown.seconds, test.shown.is_wanted), (50.0, playing));
    }
}

/// Nothing sounds that would lead, and the audio can take long. It starts where the user has read to.
#[test]
fn reading_on_in_a_chapter_that_waits_is_reading() {
    for is_told in [true, false] {
        let mut test = book(&[Silent, Silent]);
        test.open(1, 0);
        test.press_in(1, Button::Play);
        test.read(1, 0, WORDS[1]);
        assert_eq!((test.entry(0).place, test.book_place()), (Some(WORDS[1]), Some((0, WORDS[1]))));
        assert!(test.shown.is_wanted && matches!(test.shown.state, State::Waiting(_)));
        assert!(test.reader(1).follows, "the text goes with the sound once it is there");
        test.install(test.entries[0], 1.0);
        if is_told {
            test.tell();
        }
        // It has come before the player is told, too.
        test.read(1, 0, WORDS[2]);
        test.tell();
        test.settle();
        assert_eq!((&test.shown.state, test.shown.seconds), (&State::Playing, if is_told { 25.0 } else { 50.0 }));
        // Now the sound leads.
        test.read(1, 0, WORDS[3]);
        assert_eq!(test.shown.seconds, if is_told { 25.0 } else { 50.0 });
    }
}

/// The player waits on, and the reader is free: Play in it starts where the user reads.
#[test]
fn reading_on_past_a_chapter_that_waits_is_reading() {
    let mut test = book(&[Silent, Audio]);
    test.open(1, 0);
    test.press_in(1, Button::Play);
    test.read(1, 1, WORDS[2]);
    assert_eq!((test.entry(1).place, test.book_place()), (Some(WORDS[2]), Some((1, WORDS[2]))));
    assert_eq!((test.held(), test.shown.is_wanted, test.reader(1).follows), (Some(0), true, false));
    test.press_in(1, Button::Play);
    test.settle();
    assert_eq!((test.held(), test.shown.seconds), (Some(1), 50.0));
}

/// Once the awaited audio is there it leads, and the book is where it sounds. Play can find it before the player is told.
#[test]
fn the_book_comes_to_the_audio_that_was_waited_for() {
    for is_told in [true, false] {
        let mut test = book(&[Silent, Audio]);
        test.open(1, 0);
        test.press_in(1, Button::Play);
        test.read(1, 1, WORDS[2]);
        test.install(test.entries[0], 1.0);
        if is_told {
            test.tell()
        } else {
            _ = test.press(Button::Play)
        }
        assert_eq!((test.held(), test.book_place()), (Some(0), Some((0, 0))));
        test.press(Button::Pause);
        test.tell();
        assert_eq!((test.held(), test.entry(1).place), (Some(0), Some(WORDS[2])));
    }
}

/// Its words can stop before the place that was read, and it goes on at the last one.
#[test]
fn awaited_audio_does_not_take_the_book_back_to_its_last_word() {
    for (is_told, reads_on) in [(true, false), (false, false), (true, true), (false, true)] {
        let mut test = book(&[Silent, Audio]);
        test.open(1, 0);
        test.press_in(1, Button::Play);
        test.read(1, 0, WORDS[3]);
        if reads_on {
            test.read(1, 1, WORDS[1]);
        }
        test.install_words(test.entries[0], even_words(1.0)[..2].to_vec());
        if is_told {
            test.tell()
        } else {
            _ = test.press(Button::Play)
        }
        assert_eq!((test.held(), test.shown.seconds), (Some(0), 25.0));
        assert_eq!((test.entry(0).place, test.book_place()), (Some(WORDS[3]), Some((0, WORDS[3]))));
    }
}

/// The book opens where the user has read to, and Play starts there.
#[test]
fn a_reader_opened_again_is_free_while_another_chapter_waits() {
    let mut test = book(&[Silent, Audio]);
    test.open(1, 0);
    test.press_in(1, Button::Play);
    test.read(1, 1, WORDS[2]);
    test.in_reader(1, ReaderEvent::Closed);
    test.open(2, 1);
    assert_eq!((test.reader(2).follows, test.reader(2).entry), (false, test.entries[1]));
    // In the chapter that waits it goes along.
    test.open(3, 0);
    assert!(test.reader(3).follows);
    test.press_in(2, Button::Play);
    test.settle();
    assert_eq!((test.held(), test.shown.seconds), (Some(1), 50.0));
}

/// A chapter opened from the contents is no reading there either, and a link leads away only until the user reads on.
#[test]
fn chapters_and_links_while_a_chapter_waits() {
    let mut test = book(&[Silent, Silent]);
    test.open(1, 0);
    test.read(1, 0, WORDS[1]);
    test.press_in(1, Button::Play);
    test.in_reader(1, ReaderEvent::ChapterOpened(test.place(1, 0)));
    assert_eq!((test.held(), test.book_place()), (Some(0), Some((0, WORDS[1]))));
    // Of the chapter itself: it waits there, and the text goes along.
    test.press_in(1, Button::Pause);
    test.open(1, 0);
    test.press_in(1, Button::Play);
    test.in_reader(1, ReaderEvent::ChapterOpened(test.place(0, 0)));
    assert_eq!((test.shown.share, test.shown.is_wanted, test.reader(1).follows), (0.0, true, true));
    assert_eq!(test.book_place(), Some((0, WORDS[1])));

    test.in_reader(1, ReaderEvent::LinkFollowed);
    assert!(test.reader(1).is_away);
    test.read(1, 1, WORDS[2]);
    assert!(!test.reader(1).is_away);
    assert_eq!(test.book_place(), Some((1, WORDS[2])));
}

#[test]
fn reading_on_after_a_failure_is_where_play_begins() {
    let mut test = book(&[Audio]);
    test.break_audio(0);
    test.play(0);
    assert_eq!(test.shown.state, State::Failed(Failure::Unplayable));
    test.read(100, 0, WORDS[2]);
    assert_eq!((test.reader(100).seconds, test.reader(100).share), (50.0, 0.5));
    test.broken.clear();
    test.press(Button::Play);
    assert_eq!((test.shown.seconds, test.shown.is_wanted), (50.0, true));
}
