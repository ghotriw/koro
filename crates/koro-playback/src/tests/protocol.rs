//! How long a command lives, and reports that are late.

use super::*;

fn number(test: &Test) -> u64 {
    test.player.sound.as_ref().unwrap().number
}

#[test]
fn reports_of_sound_that_was_replaced_change_nothing() {
    let mut test = collection(&[Audio, Audio, Audio]);
    test.play(0);
    let old = number(&test);
    test.press(Button::Next);
    for report in [Report::Loaded(Some(5.0)), Report::Time(77.0), Report::Ended, Report::Failed] {
        assert!(test.send(Event::Sound { number: old, report }).is_empty());
        assert_eq!((test.held(), &test.shown.state, test.shown.seconds), (Some(1), &State::Preparing, 0.0));
    }
    assert!(!test.is_finished(0) && !test.is_finished(1));
    // The end twice: the second one is of the entry before.
    test.settle();
    let first = number(&test);
    test.end();
    assert_eq!(test.held(), Some(2));
    test.send(Event::Sound { number: first, report: Report::Ended });
    assert_eq!((test.held(), test.is_finished(2)), (Some(2), false));
}

/// Of one and the same sound, so its number is right.
#[test]
fn times_and_the_end_from_before_a_seek_do_not_count() {
    let mut test = book(&[Audio, Audio]);
    test.play_at(0, 98.0, true);
    test.seek(Target::Seconds(10.0));
    let seek = test.player.sound.as_ref().unwrap().seek.unwrap();
    test.report(Report::Time(99.0));
    test.report(Report::Ended);
    assert_eq!((test.held(), test.shown.seconds, test.is_finished(0)), (Some(0), 10.0, false));
    // That of a seek which another one replaced ends nothing.
    test.seek(Target::Seconds(20.0));
    test.send(Event::Sound { number: seek, report: Report::Sought });
    test.report(Report::Time(99.0));
    assert_eq!(test.shown.seconds, 20.0);
    test.settle();
    test.report(Report::Time(21.0));
    assert_eq!(test.shown.seconds, 21.0);
}

/// Which of the two comes first is up to the player, and the end is told once.
#[test]
fn the_end_counts_while_a_seek_to_the_end_is_open() {
    let ends = |playing: bool, moves: fn(&mut Test) -> Vec<Command>, is_sought_first: bool| {
        let mut test = book(&[Audio, Audio]);
        test.play_at(0, 90.0, playing);
        moves(&mut test);
        let sound = test.player.sound.as_mut().unwrap();
        let (number, seek) = (sound.number, sound.seek.take().unwrap());
        let mut reports = [(number, Report::Ended), (seek, Report::Sought)];
        if is_sought_first {
            reports.reverse();
        }
        for (number, report) in reports {
            test.send(Event::Sound { number, report });
        }
        (test.held(), test.is_finished(0), test.shown.is_wanted)
    };
    for is_sought_first in [false, true] {
        assert_eq!(ends(true, |test| test.press(Button::Skip(15.0)), is_sought_first), (Some(1), true, true));
        assert_eq!(ends(true, |test| test.seek(Target::Seconds(LENGTH)), is_sought_first), (Some(1), true, true));
    }
    // Before the end it can be from before the seek, and paused sound does not end.
    assert_eq!(ends(true, |test| test.press(Button::Skip(5.0)), false), (Some(0), false, true));
    assert_eq!(ends(false, |test| test.press(Button::Skip(15.0)), false), (Some(0), false, false));
}

/// The last entry stays, and what is told of the seek afterwards changes nothing.
#[test]
fn a_seek_to_the_end_of_the_last_entry_finishes_it() {
    let mut test = collection(&[Audio]);
    test.play_at(0, 90.0, true);
    test.press(Button::Skip(15.0));
    test.end();
    assert_eq!((&test.shown.state, test.is_finished(0)), (&State::Finished, true));
    test.settle();
    assert_eq!(test.shown.state, State::Finished);
    // It starts over.
    test.press(Button::Play);
    test.settle();
    test.report(Report::Time(1.0));
    assert_eq!((&test.shown.state, test.shown.seconds), (&State::Playing, 1.0));
}

/// Or the place would stand still for good.
#[test]
fn a_seek_whose_end_was_never_told_ends_after_two_seconds() {
    let mut test = collection(&[Audio]);
    test.play(0);
    test.seek(Target::Seconds(50.0));
    test.now += 1_999;
    test.report(Report::Time(51.0));
    assert_eq!(test.shown.seconds, 50.0);
    test.now += 1;
    test.report(Report::Time(52.0));
    assert_eq!(test.shown.seconds, 52.0);
    // Also when the next that is told is the end.
    test.seek(Target::Seconds(99.0));
    test.now += 2_000;
    test.end();
    assert_eq!(test.shown.state, State::Finished);
}

#[test]
fn paused_sound_is_where_it_was_sought_whatever_the_player_says() {
    let mut test = collection(&[Audio]);
    test.play_at(0, 50.0, false);
    for seconds in [49.98, 12.0, f64::NAN] {
        test.report(Report::Time(seconds));
        assert_eq!(test.shown.seconds, 50.0);
    }
    test.start(0);
    test.report(Report::Time(f64::NAN));
    assert_eq!(test.shown.seconds, 50.0);
}

#[test]
fn a_seek_says_whether_the_sound_goes_on() {
    let mut test = collection(&[Audio]);
    test.play(0);
    let seek = |commands: Vec<Command>| match commands[..] {
        [Command { action: Action::Seek { plays, .. }, .. }] => plays,
        _ => panic!("{commands:?}"),
    };
    assert!(seek(test.press(Button::Skip(10.0))));
    test.press(Button::Pause);
    assert!(!seek(test.press(Button::Skip(10.0))));
}

#[test]
fn playing_another_entry_is_one_command_for_the_sound() {
    let mut test = collection(&[Audio, Audio]);
    test.play(0);
    test.open(1, 1);
    let commands = test.press_in(1, Button::Play);
    let of_sound = commands.iter().filter(|command| !matches!(command.action, Action::Activate));
    assert!(matches!(of_sound.collect::<Vec<_>>()[..], [Command { action: Action::Load { plays: true, .. }, .. }]));
}

#[test]
fn an_audio_session_that_cannot_be_had_pauses() {
    let mut test = collection(&[Audio]);
    test.play(0);
    let first = test.player.session.unwrap();
    test.press(Button::Pause);
    test.press(Button::Play);
    // The earlier one stops nothing.
    test.send(Event::Sound { number: first, report: Report::ActivationFailed });
    assert_eq!(test.shown.state, State::Playing);
    let last = test.player.session.unwrap();
    test.send(Event::Sound { number: last, report: Report::Activated });
    assert_eq!(test.shown.state, State::Playing);
    test.send(Event::Sound { number: last, report: Report::ActivationFailed });
    assert_eq!(test.shown.state, State::Paused);
}

#[test]
fn a_length_that_is_not_known_is_none() {
    let mut test = collection(&[Audio, Audio]);
    test.start(0);
    test.report(Report::Loaded(Some(f64::INFINITY)));
    assert_eq!((test.shown.duration, &test.shown.state), (None, &State::Playing));
    test.report(Report::Time(30.0));
    assert_eq!(test.shown.seconds, 30.0);
    test.report(Report::Ended);
    assert_eq!((test.held(), test.is_finished(0)), (Some(1), true));
}

#[test]
fn what_is_shown_comes_only_when_it_changed() {
    let mut test = collection(&[Audio]);
    test.play_at(0, 50.0, false);
    let answer = test.machine.handle(Event::CameToFront, test.now, &test.shelf);
    assert_eq!((answer.shown, answer.commands.len()), (None, 0));
}

#[test]
fn a_late_time_does_not_take_the_place_back() {
    let mut test = collection(&[Audio]);
    test.play(0);
    test.report(Report::Time(45.0));
    test.report(Report::Time(30.0));
    test.press(Button::Pause);
    assert_eq!((test.shown.seconds, test.saved(0)), (45.0, 45.0));

    // After a seek back whose end was not told, one from before it can have counted. The next ones have to as well.
    test.press(Button::Play);
    test.seek(Target::Seconds(10.0));
    test.now += 2_000;
    test.report(Report::Time(46.0));
    test.report(Report::Time(12.0));
    assert_eq!(test.shown.seconds, 12.0);
}
