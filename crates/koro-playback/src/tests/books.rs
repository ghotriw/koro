//! A book that plays from chapter to chapter.

use super::*;

#[test]
fn the_next_chapter_of_the_flow_plays_from_its_beginning() {
    let mut test = book(&[Audio, Auxiliary, Picture, Audio]);
    test.play_at(3, 30.0, false);
    test.play(0);
    test.end();
    test.settle();
    assert_eq!((test.held(), test.shown.seconds, &test.shown.state), (Some(3), 0.0, &State::Playing));
    assert_eq!((test.is_finished(0), test.book_place()), (true, Some((3, 0))));
}

#[test]
fn a_book_ends_after_its_last_chapter_with_text() {
    let mut test = book(&[Audio, Audio, Auxiliary, Picture]);
    test.play(1);
    test.end();
    assert_eq!((test.held(), &test.shown.state), (Some(1), &State::Finished));
    assert_eq!((test.book_place(), test.library().book(test.folder).unwrap().progress), (Some((1, END)), 1.0));
}

/// Words that stop before the text say nothing about the end, but the audio does.
#[test]
fn the_end_of_the_last_chapter_is_the_end_of_the_book_also_where_the_words_stop_before_it() {
    let mut test = book(&[Audio]);
    test.install_words(test.entries[0], even_words(1.0)[..2].to_vec());
    test.tell();
    test.play(0);
    test.end();
    assert_eq!((test.book_place(), test.entry(0).place), (Some((0, END)), Some(WORDS[1])));
}

#[test]
fn a_chapter_without_audio_is_waited_for() {
    let mut test = book(&[Audio, Silent, Audio]);
    test.play(0);
    test.end();
    assert_eq!((test.held(), &test.shown.state), (Some(1), &State::Waiting(Waiting::Speech)));
    assert!(test.shown.is_wanted && test.has_mini_player());
    assert_eq!(test.book_place(), Some((1, 0)));
    assert_eq!(test.library().folder(test.folder).unwrap().last_entry, None);
    // The audio session is for sound, so it is let go meanwhile.
    assert!(test.player.session.is_none() && test.player.sound.is_none());

    test.install(test.entries[1], 1.0);
    test.tell();
    test.settle();
    assert_eq!((test.held(), &test.shown.state, test.shown.seconds), (Some(1), &State::Playing, 0.0));
    assert!(test.player.session.is_some());
}

/// Whatever comes before the first word.
#[test]
fn audio_that_was_waited_for_starts_at_its_beginning() {
    let mut test = book(&[Audio, Silent]);
    let late =
        || even_words(1.0).into_iter().map(|word| TimedWord { start: word.start + 8.0, end: word.end + 8.0, ..word });
    test.play(0);
    test.end();
    test.install_words(test.entries[1], late().collect());
    test.tell();
    assert_eq!((test.held(), test.shown.seconds), (Some(1), 0.0));

    // A tapped word starts at the word, also the first one.
    let mut test = book(&[Silent]);
    test.open(1, 0);
    test.in_reader(1, ReaderEvent::WordTapped(test.place(0, 2)));
    assert!(matches!(test.shown.state, State::Waiting(_)) && test.shown.is_wanted);
    test.install_words(test.entries[0], late().collect());
    test.tell();
    assert_eq!(test.shown.seconds, 8.0);
}

#[test]
fn a_pause_while_waiting_holds_when_the_audio_comes() {
    let mut test = book(&[Audio, Silent]);
    test.play(0);
    test.end();
    test.press(Button::Pause);
    assert!(matches!(test.shown.state, State::Waiting(_)) && !test.shown.is_wanted);
    test.press(Button::Play);
    assert!(matches!(test.shown.state, State::Waiting(_)) && test.shown.is_wanted);
    test.press(Button::Pause);
    test.install(test.entries[1], 1.0);
    test.tell();
    test.settle();
    assert_eq!((test.held(), &test.shown.state), (Some(1), &State::Paused));
}

#[test]
fn play_finds_audio_that_nobody_told_of() {
    let mut test = book(&[Audio, Silent]);
    test.play(0);
    test.end();
    test.press(Button::Pause);
    test.install(test.entries[1], 1.0);
    test.press(Button::Play);
    test.settle();
    assert_eq!((test.held(), &test.shown.state), (Some(1), &State::Playing));
}

#[test]
fn moves_from_a_waiting_chapter() {
    let mut test = book(&[Audio, Silent, Auxiliary, Audio]);
    test.play(0);
    test.end();
    test.press(Button::Next);
    assert_eq!((test.held(), test.shown.is_wanted), (Some(3), true));
    test.press(Button::Previous);
    assert_eq!((test.held(), test.shown.is_wanted), (Some(1), true));
    assert!(matches!(test.shown.state, State::Waiting(_)));
    test.press(Button::Previous);
    assert_eq!(test.held(), Some(0));
}

#[test]
fn a_chapter_that_waits_in_its_middle_asks_before_it_is_left() {
    let mut test = book(&[Silent, Audio]);
    test.open(1, 0);
    test.read(1, 0, 11);
    test.press_in(1, Button::Play);
    assert!(matches!(test.shown.state, State::Waiting(_)));
    assert_eq!((test.shown.share, test.book_place()), (0.5, Some((0, 11))));
    test.press_in(1, Button::Next);
    assert!(test.shown.question.is_some());
    test.press(Button::Decline);
    assert!(matches!(test.shown.state, State::Waiting(_)) && test.shown.is_wanted);

    // Opened at its start from the contents, whatever place it had.
    let mut test = book(&[Silent, Audio]);
    test.open(1, 0);
    test.read(1, 0, 11);
    test.in_reader(1, ReaderEvent::ChapterOpened(test.place(0, 0)));
    test.press_in(1, Button::Play);
    test.press_in(1, Button::Next);
    assert_eq!((test.held(), test.shown.question), (Some(1), None));
}

#[test]
fn what_is_waited_for_is_said() {
    let mut test = book(&[Audio, Audio]);
    test.play(0);
    test.library().free_audio(test.entries[1]).unwrap();
    test.tell();
    test.end();
    assert_eq!((test.held(), &test.shown.state), (Some(1), &State::Waiting(Waiting::Freed)));
}

#[test]
fn closing_or_deleting_a_waiting_chapter_empties_the_player() {
    let mut test = collection(&[Silent]);
    test.start(0);
    assert!(matches!(test.shown.state, State::Waiting(Waiting::Speech)));
    test.press(Button::Close);
    assert_eq!((&test.shown.state, test.has_mini_player()), (&State::Idle, false));
    test.press_in(100, Button::Play);
    test.library().delete_entry(test.entries[0]).unwrap();
    test.tell();
    assert_eq!(test.shown.state, State::Idle);
}

// The next chapter is ready before this one ends.

#[test]
fn the_next_chapter_is_prepared_half_a_minute_before_the_end() {
    let mut test = book(&[Audio, Audio]);
    test.play_at(0, 60.0, true);
    test.listen(9);
    assert!(test.player.prepared.is_none());
    test.listen(2);
    let (number, _) = test.player.prepared.clone().unwrap();
    test.end();
    assert_eq!((test.held(), test.player.sound.as_ref().unwrap().took), (Some(1), Some(number)));

    // Half a minute of listening, not of audio.
    let mut test = book(&[Audio, Audio]);
    test.press(Button::SetRate(2.0));
    test.play_at(0, 38.0, true);
    test.listen(1);
    assert!(test.player.prepared.is_none());
    test.listen(1);
    assert!(test.player.prepared.is_some());
}

#[test]
fn what_was_prepared_is_dropped_when_something_else_comes_next() {
    let drops: [fn(&mut Test); 5] = [
        |test| _ = test.press(Button::Pause),
        |test| {
            test.press(Button::Seek(Target::Seconds(10.0)));
            test.settle();
            test.listen(1);
        },
        |test| {
            test.install(test.entries[1], 2.0);
            test.tell();
        },
        |test| {
            test.set_plays_on(false);
            test.tell();
        },
        |test| test.play(2),
    ];
    for drop in drops {
        let mut test = book(&[Audio, Audio, Audio]);
        test.play_at(0, 75.0, true);
        test.listen(1);
        assert!(test.player.prepared.is_some());
        drop(&mut test);
        assert!(test.player.prepared.is_none());
    }
}

#[test]
fn a_chapter_that_could_not_be_prepared_is_loaded_as_usual() {
    let mut test = book(&[Audio, Audio]);
    test.play_at(0, 75.0, true);
    test.listen(1);
    let (number, _) = test.player.prepared.clone().unwrap();
    test.send(Event::Sound { number, report: Report::PrepareFailed });
    assert_eq!(test.shown.state, State::Playing);
    test.end();
    test.settle();
    assert_eq!((test.held(), &test.shown.state), (Some(1), &State::Playing));
    assert_eq!(test.player.sound.as_ref().unwrap().took, None);
}
