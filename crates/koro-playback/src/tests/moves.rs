//! Next and Previous.

use super::*;

#[test]
fn next_keeps_playing_or_a_pause_and_finishes_nothing() {
    for (plays_on, playing) in [(true, true), (false, true), (true, false)] {
        let mut test = collection(&[Audio, Audio, Audio]);
        test.set_plays_on(plays_on);
        test.tell();
        test.play_at(0, 30.0, playing);
        test.press(Button::Next);
        test.settle();
        assert_eq!((test.held(), test.shown.is_wanted, test.has_mini_player()), (Some(1), playing, true));
        assert!(!test.is_finished(0) && !test.is_finished(1));
        assert_eq!(test.saved(0), 30.0);
        assert_eq!(test.library().playing_entry().unwrap(), Some(test.entries[1]));
        assert_eq!(test.library().folder(test.folder).unwrap().last_entry, Some(test.entries[1]));
    }
}

#[test]
fn next_after_the_end_loads_the_next_entry_paused() {
    let mut test = collection(&[Audio, Audio]);
    test.set_plays_on(false);
    test.play(0);
    test.end();
    test.press(Button::Next);
    test.settle();
    assert_eq!((test.held(), &test.shown.state), (Some(1), &State::Paused));
}

#[test]
fn a_collection_goes_back_to_the_saved_place_of_the_entry_before() {
    let mut test = collection(&[Audio, Audio]);
    test.play_at(0, 30.0, true);
    test.press(Button::Next);
    test.settle();
    test.press(Button::Previous);
    test.settle();
    assert_eq!((test.held(), test.shown.seconds), (Some(0), 30.0));
    // There is none before it, and it never starts over.
    test.seek(Target::Seconds(40.0));
    let loads = test.player.loads;
    assert!(!test.shown.can_go_previous);
    test.press(Button::Previous);
    assert_eq!((test.held(), test.shown.seconds, test.player.loads), (Some(0), 40.0, loads));
}

#[test]
fn next_on_the_last_entry_does_nothing() {
    let mut test = collection(&[Audio, Audio, Silent]);
    test.play(0);
    assert_eq!((test.shown.can_go_previous, test.shown.can_go_next), (false, true));
    test.press(Button::Next);
    test.settle();
    assert_eq!((test.shown.can_go_previous, test.shown.can_go_next), (true, false));
    let loads = test.player.loads;
    test.press(Button::Next);
    assert_eq!((test.held(), test.player.loads, test.shown.is_wanted), (Some(1), loads, true));
}

#[test]
fn what_can_be_reached_is_known_as_the_folder_changes() {
    let mut test = collection(&[Silent, Audio, Silent]);
    test.play(1);
    assert!(!test.shown.can_go_next && !test.shown.can_go_previous);
    test.install(test.entries[2], 1.0);
    test.tell();
    test.install(test.entries[0], 1.0);
    test.tell();
    assert!(test.shown.can_go_next && test.shown.can_go_previous && test.shown.is_wanted);
    test.library().delete_entry(test.entries[2]).unwrap();
    test.tell();
    assert!(!test.shown.can_go_next && test.shown.is_wanted);
}

#[test]
fn an_entry_that_is_moved_while_it_plays_has_the_neighbours_of_its_new_folder() {
    let mut test = collection(&[Audio, Audio]);
    test.play(0);
    let loads = test.player.loads;
    let other = test.new_folder("Other");
    test.library().move_entry(test.entries[0], other).unwrap();
    test.tell();
    assert_eq!((test.held(), test.player.loads, test.shown.is_wanted), (Some(0), loads, true));
    assert_eq!((test.shown.can_go_next, test.shown.folder), (false, Some(other)));
}

#[test]
fn a_move_passes_over_what_cannot_be_played() {
    for playing in [true, false] {
        let mut test = collection(&[Audio, Audio, Audio]);
        test.break_audio(1);
        test.play_at(0, 30.0, playing);
        test.press(Button::Next);
        test.settle();
        assert_eq!((test.held(), test.shown.is_wanted), (Some(2), playing));
        assert_eq!(test.shown.skipped.as_deref(), Some("Entry 1"));
        test.press(Button::Previous);
        test.settle();
        assert_eq!((test.held(), test.shown.seconds), (Some(0), 30.0));
        // The user asks for it: now it fails.
        test.play(1);
        assert_eq!((test.held(), &test.shown.state), (Some(1), &State::Failed(Failure::Unplayable)));
    }
}

#[test]
fn when_nothing_there_can_be_played_it_stays_where_it_was() {
    for playing in [true, false] {
        for (from, button) in [(0, Button::Next), (2, Button::Previous)] {
            let mut test = collection(&[Audio, Audio, Audio]);
            for index in (0..3).filter(|&index| index != from) {
                test.break_audio(index);
            }
            test.play_at(from, 40.0, playing);
            test.press(button.clone());
            test.settle();
            let expected = if playing { State::Playing } else { State::Paused };
            assert_eq!((test.held(), &test.shown.state, test.shown.seconds), (Some(from), &expected, 40.0));
            assert_eq!((test.saved(from), test.is_finished(from)), (40.0, false));
            assert!(test.shown.skipped.is_some() && test.has_mini_player());
        }
    }
}

#[test]
fn when_where_it_began_is_deleted_it_fails_at_what_cannot_be_played() {
    for asks in [true, false] {
        let mut test = collection(&[Audio, Audio]);
        test.break_audio(1);
        test.play(0);
        if asks {
            test.press(Button::Next);
        } else {
            test.end();
        }
        // Before the player is told of it.
        test.library().delete_entry(test.entries[0]).unwrap();
        test.settle();
        assert_eq!((test.held(), &test.shown.state), (Some(1), &State::Failed(Failure::Unplayable)));
        assert!(test.player.sound.is_none() && test.player.session.is_none() && !test.shown.is_wanted);
    }
}

/// The place where the first press was, not the entry in between that did not load.
#[test]
fn after_quick_presses_among_broken_entries_it_is_back_where_they_began() {
    let mut test = collection(&[Audio, Audio, Audio, Audio]);
    (1..4).for_each(|index| test.break_audio(index));
    test.play_at(0, 40.0, true);
    test.press(Button::Next);
    test.press(Button::Next);
    test.settle();
    // On the way there a second press was made, and it tried what lies ahead of it.
    assert_eq!((test.held(), test.shown.seconds, &test.shown.state), (Some(0), 40.0, &State::Playing));
}

#[test]
fn quick_presses_end_at_the_right_entry() {
    let mut test = collection(&[Audio, Audio, Audio, Audio, Audio]);
    test.start(0);
    for _ in 0..3 {
        test.press(Button::Next);
    }
    test.settle();
    assert_eq!((test.held(), &test.shown.state), (Some(3), &State::Playing));
    test.press(Button::Previous);
    test.press(Button::Previous);
    assert_eq!(test.held(), Some(1));
}

// Books.

#[test]
fn a_chapter_opens_at_its_beginning_wherever_the_user_was_in_it() {
    for playing in [true, false] {
        let mut test = book(&[Audio, Audio, Audio]);
        test.play_at(0, 30.0, false);
        test.play_at(2, 30.0, false);
        test.play_at(1, 0.0, playing);
        test.press(Button::Next);
        assert_eq!((test.held(), test.shown.seconds, test.shown.is_wanted), (Some(2), 0.0, playing));
        // The user chose it, also on a pause.
        assert_eq!(test.book_place(), Some((2, 0)));
        test.settle();
        test.press(Button::Previous);
        test.press(Button::Previous);
        assert_eq!((test.held(), test.shown.seconds, test.book_place()), (Some(0), 0.0, Some((0, 0))));
    }
}

#[test]
fn a_book_asks_from_one_percent_of_a_chapter_on() {
    for (seconds, asks) in [(0.0, false), (0.99, false), (1.0, true), (50.0, true), (100.0, true)] {
        for playing in [true, false] {
            let mut test = book(&[Audio, Audio]);
            test.play_at(0, seconds, playing);
            test.press(Button::Next);
            assert_eq!(test.shown.question.is_some(), asks, "{seconds}");
            assert_eq!(test.held(), Some(if asks { 0 } else { 1 }));
        }
    }
}

#[test]
fn an_answer_moves_or_changes_nothing() {
    let mut test = book(&[Audio, Audio]);
    test.play_at(0, 50.0, true);
    let loads = test.player.loads;
    test.press_in(100, Button::Next);
    // In the window it was pressed in.
    let question = Question { direction: Direction::Forward, from: Source::Reader(100) };
    assert_eq!(test.shown.question, Some(question));
    test.press(Button::Decline);
    assert_eq!((test.shown.question, test.held(), test.player.loads), (None, Some(0), loads));
    assert_eq!((test.shown.seconds, test.shown.is_wanted), (50.0, true));
    test.press(Button::Confirm);
    assert_eq!(test.held(), Some(0));

    test.press(Button::Next);
    test.press(Button::Confirm);
    assert_eq!((test.held(), test.shown.seconds, test.shown.question), (Some(1), 0.0, None));
    // Nowhere to go: nothing is asked.
    test.settle();
    test.seek(Target::Seconds(50.0));
    test.press(Button::Next);
    assert_eq!(test.shown.question, None);
}

#[test]
fn the_system_is_never_asked() {
    let mut test = book(&[Audio, Audio]);
    test.play_at(0, 50.0, true);
    test.press_at(Source::System, Button::Next);
    assert_eq!((test.shown.question, test.held()), (None, Some(1)));
}

#[test]
fn a_question_is_withdrawn_when_the_chapter_ends_by_itself() {
    let mut test = book(&[Audio, Audio, Audio]);
    test.play_at(0, 50.0, true);
    test.press(Button::Next);
    assert!(test.shown.question.is_some());
    test.end();
    assert_eq!((test.held(), test.shown.question), (Some(1), None));
    test.press(Button::Confirm);
    assert_eq!(test.held(), Some(1));
}

#[test]
fn a_collection_moves_at_once_and_opens_at_the_saved_place() {
    let mut test = collection(&[Audio, Audio]);
    test.play_at(1, 30.0, false);
    test.play_at(0, 50.0, true);
    test.press(Button::Next);
    assert_eq!((test.shown.question, test.held(), test.shown.seconds), (None, Some(1), 30.0));
    // Also when it goes on by itself.
    test.play(0);
    test.end();
    assert_eq!((test.held(), test.shown.seconds), (Some(1), 30.0));
}

#[test]
fn a_chapter_that_cannot_be_played_is_not_passed_over() {
    let mut test = book(&[Audio, Audio, Audio]);
    test.break_audio(1);
    test.play(0);
    test.end();
    test.settle();
    assert_eq!((test.held(), &test.shown.state), (Some(1), &State::Failed(Failure::Unplayable)));
}
