//! Playing, pausing, the end of an entry and what comes after it.

use super::*;

#[test]
fn playing_three_entries_in_a_row_ends_with_the_last() {
    let mut test = collection(&[Audio, Audio, Audio]);
    for index in 0..3 {
        test.start(index);
    }
    assert_eq!((test.held(), &test.shown.state), (Some(2), &State::Preparing));
    test.settle();
    assert_eq!(test.shown.state, State::Playing);
}

#[test]
fn a_pause_keeps_the_audio_loaded() {
    let mut test = collection(&[Audio]);
    test.start(0);
    test.press(Button::Pause);
    test.settle();
    assert_eq!(test.shown.state, State::Paused);
    let commands = test.press(Button::Play);
    assert!(commands.iter().any(|command| command.action == Action::Start));
    assert_eq!(test.player.loads, 1);
}

#[test]
fn opening_another_entry_leaves_what_was_played() {
    for playing in [true, false] {
        let mut test = collection(&[Audio, Audio]);
        test.play_at(0, 30.0, playing);
        test.open(1, 1);
        test.in_reader(1, ReaderEvent::Closed);
        assert_eq!((test.held(), test.shown.is_wanted, test.has_mini_player()), (Some(0), playing, true));
        assert_eq!(test.player.loads, 1);
    }
}

#[test]
fn an_entry_that_was_only_opened_goes_with_its_reader() {
    let mut test = collection(&[Audio, Audio]);
    test.open(1, 0);
    test.settle();
    assert_eq!((test.held(), test.has_mini_player()), (Some(0), false));
    // A second reader of it keeps it, and another entry in front does not take it back.
    test.open(2, 0);
    test.in_reader(1, ReaderEvent::Closed);
    assert_eq!(test.held(), Some(0));
    test.in_reader(2, ReaderEvent::Closed);
    assert_eq!((&test.shown.state, test.player.sound.is_none()), (&State::Idle, true));
    assert_eq!(test.library().playing_entry().unwrap(), None);
}

#[test]
fn leaving_the_reader_keeps_playing() {
    let mut test = collection(&[Audio]);
    test.play_at(0, 50.0, true);
    test.in_reader(100, ReaderEvent::Closed);
    assert_eq!((test.held(), &test.shown.state, test.has_mini_player()), (Some(0), &State::Playing, true));
}

#[test]
fn the_next_launch_shows_the_entry_that_played_last_paused() {
    let mut test = collection(&[Audio, Audio]);
    test.play_at(1, 50.0, false);
    test.relaunch();
    assert_eq!((test.held(), &test.shown.state, test.shown.seconds), (Some(1), &State::Paused, 50.0));
    assert!(test.has_mini_player());
    test.open(1, 0);
    assert_eq!(test.held(), Some(1));

    test.library().delete_entry(test.entries[1]).unwrap();
    test.relaunch();
    assert_eq!(test.shown.state, State::Idle);
}

#[test]
fn closing_the_mini_player_ends_and_forgets() {
    for playing in [true, false] {
        let mut test = book(&[Audio, Audio]);
        test.play_at(0, 30.0, playing);
        test.press(Button::Close);
        // The open reader has the entry now, as if it had just been opened.
        assert_eq!((test.has_mini_player(), test.shown.is_wanted), (false, false));
        assert_eq!((test.saved(0), test.book_place()), (30.0, Some((0, WORDS[1]))));
        assert!(test.player.session.is_none());
        test.relaunch();
        assert_eq!(test.shown.state, State::Idle);
    }
}

#[test]
fn closing_the_mini_player_after_a_failure_empties_it() {
    let mut test = collection(&[Audio]);
    let AudioState::Here(file) = test.entry(0).audio else { panic!() };
    std::fs::remove_file(file).unwrap();
    test.start(0);
    assert_eq!((&test.shown.state, test.has_mini_player()), (&State::Failed(Failure::NoAudio), true));
    assert!(!test.shown.is_wanted);
    test.press(Button::Close);
    assert_eq!(test.shown.state, State::Idle);
    test.relaunch();
    assert_eq!(test.shown.state, State::Idle);
}

#[test]
fn closing_the_mini_player_gives_the_player_to_the_open_reader() {
    let mut test = collection(&[Audio, Audio, Silent]);
    test.play(0);
    test.in_reader(100, ReaderEvent::Closed);
    test.open(1, 1);
    test.press(Button::Close);
    assert_eq!((test.held(), test.shown.is_wanted, test.has_mini_player()), (Some(1), false, false));
    // One without audio is left alone.
    test.press_in(1, Button::Play);
    test.in_reader(1, ReaderEvent::Closed);
    test.open(2, 2);
    test.press(Button::Close);
    assert_eq!(test.shown.state, State::Idle);
}

// The end.

#[test]
fn an_entry_that_ends_is_finished_and_the_next_one_plays() {
    let mut test = collection(&[Audio, Audio, Audio]);
    test.play(0);
    test.end();
    assert_eq!((test.held(), test.shown.is_wanted, test.has_mini_player()), (Some(1), true, true));
    assert_eq!((test.is_finished(0), test.is_finished(1)), (true, false));
    assert_eq!((test.entry(0).place, test.saved(0)), (Some(END), LENGTH));
    test.relaunch();
    assert_eq!(test.held(), Some(1));
}

#[test]
fn the_last_entry_and_a_folder_that_does_not_play_on_end_there() {
    let mut test = collection(&[Audio, Audio]);
    test.play(1);
    test.end();
    assert_eq!((test.held(), &test.shown.state, test.shown.is_wanted), (Some(1), &State::Finished, false));
    assert!(test.is_finished(1) && test.has_mini_player());

    test.set_plays_on(false);
    test.tell();
    test.play(0);
    test.end();
    assert_eq!((test.held(), &test.shown.state), (Some(0), &State::Finished));

    // Play starts over, which does not make it unfinished.
    let commands = test.press(Button::Play);
    assert!(commands.iter().any(|command| command.action == Action::Seek { seconds: 0.0, plays: true }));
    assert_eq!((&test.shown.state, test.shown.seconds, test.is_finished(0)), (&State::Playing, 0.0, true));
}

#[test]
fn the_order_at_the_moment_of_the_end_decides() {
    let mut test = collection(&[Audio, Audio, Audio]);
    test.play(0);
    let [one, two, three] = test.entries[..] else { panic!() };
    // The machine was not told of it yet.
    test.library().order_entries(test.folder, &[three, one, two]).unwrap();
    test.end();
    assert_eq!(test.held(), Some(1));
}

#[test]
fn what_cannot_be_played_is_passed_over_on_the_way() {
    let mut test = collection(&[Audio, Audio, Silent, Audio]);
    test.break_audio(1);
    test.play(0);
    test.end();
    test.settle();
    assert_eq!((test.held(), &test.shown.state), (Some(3), &State::Playing));
    assert_eq!(test.shown.skipped.as_deref(), Some("Entry 1"));
    assert!(!test.is_finished(1));
    // The user moves on.
    test.play(0);
    assert_eq!(test.shown.skipped, None);
}

#[test]
fn when_nothing_after_it_can_be_played_the_last_entry_stays_at_its_end() {
    let mut test = collection(&[Audio, Audio]);
    test.break_audio(1);
    test.play(0);
    test.end();
    test.settle();
    assert_eq!((test.held(), &test.shown.state, test.shown.is_wanted), (Some(0), &State::Finished, false));
    assert_eq!((test.shown.seconds, test.shown.skipped.is_some(), test.is_finished(0)), (LENGTH, true, true));
    assert_eq!(test.library().playing_entry().unwrap(), Some(test.entries[0]));
    test.press(Button::Play);
    assert_eq!((test.shown.seconds, test.shown.is_wanted), (0.0, true));

    // Moved while it loads again, it is not finished any more.
    test.settle();
    test.end();
    test.report(Report::Failed);
    assert_eq!(test.held(), Some(0));
    test.seek(Target::Seconds(25.0));
    test.settle();
    assert_eq!((&test.shown.state, test.shown.seconds), (&State::Paused, 25.0));
}

#[test]
fn an_entry_the_user_plays_themselves_fails() {
    let mut test = collection(&[Audio, Audio]);
    test.break_audio(0);
    test.play(0);
    assert_eq!((&test.shown.state, test.shown.is_wanted), (&State::Failed(Failure::Unplayable), false));
    assert_eq!((test.held(), &test.shown.skipped), (Some(0), &None));
    assert!(test.player.session.is_none());
    // Play tries again.
    test.broken.clear();
    test.press(Button::Play);
    test.settle();
    assert_eq!(test.shown.state, State::Playing);
}

/// koro-swift does the same for a file that was damaged further on.
#[test]
fn sound_that_breaks_off_stops_at_the_last_place_heard() {
    let mut test = collection(&[Audio, Audio]);
    test.play(0);
    test.listen(5);
    test.report(Report::Failed);
    assert_eq!((test.held(), &test.shown.state), (Some(0), &State::Failed(Failure::Unplayable)));
    assert_eq!(test.saved(0), 5.0);
}

// Where it starts.

#[test]
fn a_saved_place_at_the_end_starts_over() {
    for (seconds, start) in [(LENGTH, 0.0), (99.6, 0.0), (99.0, 99.0), (30.0, 30.0)] {
        let mut test = collection(&[Audio]);
        test.play_at(0, seconds, false);
        let place = test.saved(0);
        test.relaunch();
        assert_eq!(test.shown.seconds, start, "{seconds}");
        // Starting there is no move to note.
        test.send(Event::WentToBackground);
        assert_eq!(test.saved(0), place);
    }
}

#[test]
fn moving_past_the_end_stops_at_the_end() {
    let mut test = collection(&[Audio, Audio]);
    test.play_at(0, 90.0, true);
    test.press(Button::Skip(30.0));
    assert_eq!(test.shown.seconds, LENGTH);
    test.press(Button::Skip(-130.0));
    assert_eq!(test.shown.seconds, 0.0);
    // Before the end is known.
    test.start(1);
    test.seek(Target::Seconds(500.0));
    test.settle();
    assert_eq!(test.shown.seconds, LENGTH);
}

// Interruptions.

#[test]
fn after_an_interruption_it_goes_on_only_when_the_system_says_so() {
    for resumes in [true, false] {
        let mut test = collection(&[Audio]);
        test.play(0);
        test.send(Event::InterruptionBegan);
        assert_eq!(test.shown.state, State::Paused);
        test.send(Event::InterruptionEnded { resumes });
        assert_eq!(test.shown.is_wanted, resumes);
        // It was answered.
        test.press(Button::Pause);
        test.send(Event::InterruptionEnded { resumes: true });
        assert!(!test.shown.is_wanted);
    }
}

#[test]
fn an_interruption_starts_nothing_that_the_user_stopped() {
    let mut test = collection(&[Audio]);
    test.play_at(0, 10.0, false);
    let ends = Event::InterruptionEnded { resumes: true };
    test.send(Event::InterruptionBegan);
    test.send(ends.clone());
    assert!(!test.shown.is_wanted);

    for button in [Button::Pause, Button::Seek { entry: test.entries[0], to: Target::Seconds(5.0) }, Button::Close] {
        test.press_in(100, Button::Play);
        test.send(Event::InterruptionBegan);
        test.press(button.clone());
        test.send(ends.clone());
        assert!(!test.shown.is_wanted, "{button:?}");
    }
    assert!(!test.has_mini_player() && test.player.session.is_none());
}

#[test]
fn pulled_out_headphones_pause_for_good() {
    let mut test = collection(&[Audio]);
    test.play(0);
    test.send(Event::OutputLost);
    test.send(Event::InterruptionEnded { resumes: true });
    assert_eq!(test.shown.state, State::Paused);
}

// The library cannot be read.

#[test]
fn an_unreadable_library_stops_the_sound_and_forgets_nothing() {
    let mut test = collection(&[Audio, Audio]);
    test.play_at(0, 50.0, true);
    test.shelf.fails.set(true);
    test.press(Button::Next);
    assert!(matches!(&test.shown.state, State::Failed(Failure::Library(reason)) if reason.contains("unreadable")));
    assert_eq!((test.held(), test.player.sound.is_none()), (Some(0), true));
    // Nothing counts from the place it had.
    test.press(Button::Skip(10.0));
    test.shelf.fails.set(false);
    assert_eq!(test.saved(0), 50.0);
    test.press(Button::Play);
    test.settle();
    assert_eq!((test.held(), &test.shown.state, test.shown.seconds), (Some(0), &State::Playing, 50.0));

    test.shelf.fails.set(true);
    test.relaunch();
    assert_eq!(test.shown.state, State::Idle);
    test.shelf.fails.set(false);
    test.relaunch();
    assert_eq!(test.held(), Some(0));
}

#[test]
fn a_rate_is_kept_for_what_comes() {
    let mut test = collection(&[Audio, Audio]);
    test.play(0);
    assert!(matches!(test.press(Button::SetRate(1.5))[..], [Command { action: Action::SetRate(1.5), .. }]));
    assert!(test.press(Button::SetRate(f64::NAN)).is_empty() && test.press(Button::SetRate(0.0)).is_empty());
    let commands = test.end();
    assert!(commands.iter().any(|command| matches!(command.action, Action::Load { rate: 1.5, .. })));
    assert_eq!(test.shown.rate, 1.5);
}

#[test]
fn play_in_the_reader_of_a_text_that_was_heard_to_its_end_starts_over() {
    for index in [0, 1] {
        for is_book in [true, false] {
            let chapters = [Audio, Audio, Audio];
            let mut test = if is_book { book(&chapters) } else { collection(&chapters) };
            test.set_plays_on(false);
            test.play(0);
            test.end();
            test.relaunch();
            // It is held, or another one is.
            if index == 1 {
                test.play(1);
            }
            let place = test.place(0, END);
            let book = test.book_id(0);
            test.in_reader(1, ReaderEvent::Opened { book, place, is_chosen: index == 1 && is_book });
            if index == 1 && is_book {
                test.press(Button::Pause);
            }
            test.press_in(1, Button::Play);
            test.settle();
            assert_eq!((test.held(), test.shown.seconds, &test.shown.state), (Some(0), 0.0, &State::Playing));
        }
    }
}

#[test]
fn play_in_a_reader_at_the_saved_place_has_its_exact_seconds() {
    let mut test = collection(&[Audio, Audio]);
    test.play_at(0, 33.0, false);
    test.play(1);
    test.open(1, 0);
    test.press_in(1, Button::Play);
    assert_eq!((test.held(), test.shown.seconds), (Some(0), 33.0));
}

/// The sound was 13 seconds on since the last note.
#[test]
fn what_was_heard_before_the_library_could_not_be_read_is_noted_later() {
    for button in [Button::Play, Button::Close] {
        let mut test = book(&[Audio, Audio]);
        test.play_at(0, 45.0, true);
        test.listen(13);
        test.shelf.fails.set(true);
        test.press(Button::Next);
        test.press(Button::Skip(5.0));
        assert!(matches!(test.shown.state, State::Failed(Failure::Library(_))));
        test.shelf.fails.set(false);
        assert_eq!(test.saved(0), 45.0);
        test.press(button.clone());
        assert_eq!((test.saved(0), test.book_place()), (58.0, Some((0, WORDS[2]))));
        if button == Button::Play {
            assert_eq!((test.shown.seconds, test.shown.is_wanted), (58.0, true));
        }
    }
}

#[test]
fn an_interruption_that_begins_twice_is_one() {
    let mut test = collection(&[Audio]);
    test.play(0);
    test.send(Event::InterruptionBegan);
    test.send(Event::InterruptionBegan);
    test.send(Event::InterruptionEnded { resumes: true });
    assert!(test.shown.is_wanted);
    test.send(Event::InterruptionBegan);
    test.press(Button::Pause);
    test.send(Event::InterruptionBegan);
    test.send(Event::InterruptionEnded { resumes: true });
    assert!(!test.shown.is_wanted);
}

#[test]
fn reading_during_an_interruption_is_the_word_of_the_user() {
    let events: [fn(&Test) -> ReaderEvent; 3] = [
        |test| ReaderEvent::ReadTo(test.place(1, WORDS[1])),
        |test| ReaderEvent::PlaceChosen(test.place(0, WORDS[2])),
        |test| ReaderEvent::ChapterOpened(test.place(1, 0)),
    ];
    for event in events {
        let mut test = book(&[Audio, Audio]);
        test.play(0);
        test.send(Event::InterruptionBegan);
        test.in_reader(100, event(&test));
        test.send(Event::InterruptionEnded { resumes: true });
        assert!(!test.shown.is_wanted);
    }
    // Another text says nothing about this one.
    let mut test = collection(&[Audio, Audio]);
    test.play(0);
    test.open(1, 1);
    test.send(Event::InterruptionBegan);
    test.read(1, 1, WORDS[1]);
    test.send(Event::InterruptionEnded { resumes: true });
    assert_eq!((test.held(), test.shown.is_wanted), (Some(0), true));
}

/// Not that nothing comes next.
#[test]
fn a_folder_that_cannot_be_read_is_a_failure() {
    let mut test = collection(&[Audio, Audio]);
    test.play_at(0, 30.0, true);
    test.press(Button::Skip(5.0));
    test.settle();
    test.shelf.queue_fails.set(true);
    // Nothing asks for it here.
    test.listen(1);
    assert_eq!(test.shown.state, State::Playing);
    test.set_plays_on(false);
    test.tell();
    assert!(matches!(test.shown.state, State::Failed(Failure::Library(_))));
    assert!(test.player.sound.is_none());
    test.shelf.queue_fails.set(false);
    test.press(Button::Play);
    assert_eq!((test.shown.seconds, test.shown.can_go_next), (36.0, true));
}

#[test]
fn an_answer_during_an_interruption_is_the_word_of_the_user() {
    for (button, resumes) in [(Button::Confirm, false), (Button::Decline, true)] {
        let mut test = book(&[Audio, Audio]);
        test.play_at(0, 50.0, true);
        test.press(Button::Next);
        test.send(Event::InterruptionBegan);
        test.press(button.clone());
        test.send(Event::InterruptionEnded { resumes: true });
        assert_eq!(test.shown.is_wanted, resumes, "{button:?}");
    }
    // A button of another text is none for this one.
    let mut test = collection(&[Audio, Audio]);
    test.play(0);
    test.open(1, 1);
    test.send(Event::InterruptionBegan);
    test.press_in(1, Button::Skip(10.0));
    test.send(Event::InterruptionEnded { resumes: true });
    assert_eq!((test.held(), test.shown.is_wanted), (Some(0), true));
}

#[test]
fn closing_the_mini_player_leaves_the_readers_at_the_exact_second() {
    let mut test = book(&[Audio, Audio]);
    test.play_at(0, 60.0, true);
    test.open(1, 0);
    test.press(Button::Close);
    assert_eq!((test.reader(1).seconds, test.reader(100).seconds), (60.0, 60.0));
    let mut test = collection(&[Audio]);
    test.play_at(0, 60.0, true);
    test.library().delete_entry(test.entries[0]).unwrap();
    test.tell();
    assert_eq!(test.reader(100).seconds, 60.0);
}

#[test]
fn a_chapter_that_was_only_opened_is_not_what_played_last() {
    let acts: [fn(&mut Test); 4] = [
        |test| _ = test.press_in(100, Button::Play),
        |test| _ = test.press_in(100, Button::Skip(5.0)),
        |test| test.read(100, 1, 1),
        |test| _ = test.seek_text(WORDS[1]),
    ];
    for chapter in [Audio, Silent] {
        for act in acts {
            let mut test = book(&[Audio, chapter]);
            test.play_at(0, 60.0, false);
            test.in_reader(100, ReaderEvent::ChapterOpened(test.place(1, 0)));
            assert_eq!(test.held(), Some(1));
            assert_eq!(test.library().playing_entry().unwrap(), Some(test.entries[0]));
            act(&mut test);
            let is_used = chapter == Audio || test.shown.is_wanted || test.entry(1).place.is_some();
            let last = test.library().playing_entry().unwrap();
            assert_eq!(last, Some(test.entries[usize::from(is_used)]));
        }
    }
    let mut test = book(&[Audio, Audio]);
    test.play_at(0, 60.0, false);
    test.in_reader(100, ReaderEvent::ChapterOpened(test.place(1, 0)));
    test.relaunch();
    assert_eq!((test.held(), test.shown.seconds), (Some(0), 60.0));
}

// The lock screen.

#[test]
fn the_lock_screen_has_nothing_before_the_first_play() {
    let mut test = collection(&[Audio, Audio]);
    assert!(!test.shown.is_offered);
    test.open(1, 0);
    assert!(test.shown.entry.is_some() && !test.shown.is_offered, "it was only opened");
    test.press_in(1, Button::Play);
    assert!(test.shown.is_offered);
    test.press(Button::Pause);
    assert!(test.shown.is_offered);
    test.press(Button::Next);
    assert_eq!((test.held(), test.shown.is_wanted, test.shown.is_offered), (Some(1), false, true));

    test.relaunch();
    assert!(test.has_mini_player() && !test.shown.is_offered, "a launch only brings it back");
    test.press(Button::Play);
    assert!(test.shown.is_offered);
}

#[test]
fn the_lock_screen_keeps_what_finished_until_the_player_lets_it_go() {
    let mut test = collection(&[Audio]);
    test.play(0);
    test.end();
    assert_eq!((&test.shown.state, test.shown.is_offered), (&State::Finished, true));
    test.press(Button::Close);
    assert!(!test.shown.is_offered);
    // The same one again.
    test.play(0);
    assert!(test.shown.is_offered);
}

#[test]
fn the_lock_screen_loses_what_cannot_be_played() {
    let mut test = collection(&[Audio]);
    test.play(0);
    test.report(Report::Failed);
    assert!(matches!(test.shown.state, State::Failed(_)) && !test.shown.is_offered);
    test.press(Button::Play);
    assert!(test.shown.is_offered, "it is tried again");
}

#[test]
fn the_lock_screen_keeps_a_chapter_that_waits_for_its_audio() {
    let mut test = book(&[Audio, Silent]);
    test.play(0);
    test.press(Button::Next);
    assert_eq!((test.held(), &test.shown.state), (Some(1), &State::Waiting(Waiting::Model)));
    assert!(test.shown.is_offered);
    test.press(Button::Pause);
    assert!(test.shown.is_offered);
}
