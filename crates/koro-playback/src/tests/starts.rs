//! Where the sound starts: the table of `docs/playback-start.md`, in every order of what happens.

use super::*;

#[derive(Debug, Clone, Copy, PartialEq)]
enum Saved {
    Nothing,
    /// At 30 seconds, in the second word.
    Middle,
    /// Heard to its end.
    End,
    /// Read, not heard, in the last word.
    LastWord,
}

#[derive(Debug, Clone, Copy, PartialEq)]
enum Done {
    Nothing,
    Read(u32),
    /// Opened from the contents.
    Opened(u32),
    Tapped(u32),
    Skipped(f64),
    /// Another device was there.
    Arrived(u32, Option<f64>),
    /// In which everything is said twice as fast.
    OtherAudio,
}

/// `L`: the player tells that the audio is loaded. `P`: Play. `A`: what is done. `I`: the audio comes that was not there.
const WITH_A_FILE: [&str; 5] = ["ALP", "LAP", "APL", "PAL", "LPA"];
const WAITING: [&str; 3] = ["API", "PAI", "AIP"];

fn words(is_partial: bool, pace: f64) -> Vec<TimedWord> {
    even_words(pace)[..if is_partial { 2 } else { 4 }].to_vec()
}

fn start(in_book: bool, is_partial: bool, saved: Saved, done: Done, order: &str) -> f64 {
    let waits = order.contains('I');
    let chapters = [if waits { Silent } else { Audio }, Audio];
    let mut test = if in_book { book(&chapters) } else { collection(&chapters) };
    let seconds = |seconds| if waits { None } else { Some(seconds) };
    if !waits {
        test.install_words(test.entries[0], words(is_partial, 1.0));
    }
    match saved {
        Saved::Nothing => {}
        Saved::Middle => test.arrive(0, WORDS[1], seconds(30.0), 0),
        Saved::End => test.arrive(0, if is_partial { WORDS[1] } else { END }, seconds(LENGTH), 0),
        Saved::LastWord => test.arrive(0, WORDS[3], None, 0),
    }
    test.tell();
    test.open(1, 0);
    for step in order.chars() {
        match (step, done) {
            ('L', _) => test.settle(),
            ('P', _) => _ = test.press_in(1, Button::Play),
            ('I', _) => {
                test.install_words(test.entries[0], words(is_partial, 1.0));
                test.tell();
                test.settle();
            }
            (_, Done::Nothing) => {}
            (_, Done::Read(offset)) => test.read(1, 0, offset),
            (_, Done::Opened(offset)) => _ = test.in_reader(1, ReaderEvent::ChapterOpened(test.place(0, offset))),
            (_, Done::Tapped(offset)) => _ = test.in_reader(1, ReaderEvent::WordTapped(test.place(0, offset))),
            (_, Done::Skipped(seconds)) => _ = test.press_in(1, Button::Skip(seconds)),
            (_, Done::Arrived(offset, at)) => {
                test.arrive(0, offset, at.filter(|_| !waits), 60_000);
                test.tell();
            }
            (_, Done::OtherAudio) => {
                if !waits {
                    test.install_words(test.entries[0], words(is_partial, 0.5));
                    test.tell();
                }
            }
        }
    }
    test.settle();
    assert_eq!(test.shown.state, State::Playing);
    test.shown.seconds
}

/// What the table says.
fn expected(is_partial: bool, saved: Saved, done: Done, order: &str) -> f64 {
    let waits = order.contains('I');
    let is_played = order.find('P') < order.find('A');
    let word = |offset: u32| {
        let index = WORDS.iter().rposition(|&start| start <= offset).unwrap();
        25.0 * index.min(if is_partial { 1 } else { 3 }) as f64
    };
    let unchanged = match saved {
        Saved::Nothing => 0.0,
        Saved::Middle if waits => 25.0,
        Saved::Middle => 30.0,
        // Without audio only the place in the text is known.
        Saved::End if waits && is_partial => 25.0,
        Saved::End => 0.0,
        Saved::LastWord => word(WORDS[3]),
    };
    match done {
        Done::Nothing => unchanged,
        Done::Tapped(offset) => word(offset),
        Done::Skipped(seconds) if !waits => (unchanged + seconds).max(0.0),
        Done::Skipped(_) => unchanged,
        Done::OtherAudio if waits => unchanged,
        // It was at its beginning already. Before it is loaded nobody knows that it was heard to its end.
        Done::OtherAudio if saved == Saved::End && (!is_partial || order == "LPA") => 0.0,
        Done::OtherAudio if saved == Saved::Nothing => 0.0,
        Done::OtherAudio => word(if saved == Saved::LastWord { WORDS[3] } else { WORDS[1] }) / 2.0,
        // Playing, the sound leads. What waits for its audio does not sound yet.
        Done::Read(_) | Done::Opened(_) if is_played && !waits => unchanged,
        Done::Arrived(..) if is_played => unchanged,
        Done::Arrived(_, Some(seconds)) if !waits => seconds,
        Done::Read(offset) | Done::Opened(offset) | Done::Arrived(offset, _) => {
            // In the word where the sound is already it stays.
            let is_there = !waits && saved == Saved::Middle && word(offset) == 25.0;
            if is_there && !matches!(done, Done::Arrived(..)) { 30.0 } else { word(offset) }
        }
    }
}

#[test]
fn the_last_thing_the_user_did_decides_in_every_order() {
    let done = [
        Done::Nothing,
        Done::Read(WORDS[0] + 1),
        Done::Read(WORDS[3]),
        Done::Opened(WORDS[1]),
        Done::Tapped(WORDS[1]),
        Done::Skipped(-20.0),
        Done::Skipped(20.0),
        Done::Arrived(WORDS[1], Some(35.0)),
        Done::Arrived(WORDS[3], None),
        Done::OtherAudio,
    ];
    let check = |in_book, is_partial, saved| {
        let mut wrong = vec![];
        for done in done {
            for order in WITH_A_FILE.into_iter().chain(WAITING) {
                let start = start(in_book, is_partial, saved, done, order);
                let expected = expected(is_partial, saved, done, order);
                if start != expected {
                    let case = format!("book {in_book}, partial {is_partial}, {saved:?}, {done:?}, {order}");
                    wrong.push(format!("{case}: {start}, not {expected}"));
                }
            }
        }
        wrong
    };
    let wrong: Vec<_> = std::thread::scope(|scope| {
        let mut threads = vec![];
        for in_book in [true, false] {
            for is_partial in [false, true] {
                for saved in [Saved::Nothing, Saved::Middle, Saved::End, Saved::LastWord] {
                    threads.push(scope.spawn(move || check(in_book, is_partial, saved)));
                }
            }
        }
        threads.into_iter().flat_map(|thread| thread.join().unwrap()).collect()
    });
    assert!(wrong.is_empty(), "{} wrong:\n{}", wrong.len(), wrong.join("\n"));
}

/// An entry whose words stop at 50 of its 100 seconds, heard to its end.
fn heard_to_the_end() -> Test {
    let mut test = collection(&[Audio, Audio]);
    test.install_words(test.entries[0], words(true, 1.0));
    test.arrive(0, WORDS[1], Some(LENGTH), 0);
    test.tell();
    test
}

#[test]
fn what_was_heard_to_its_end_starts_over_also_while_the_player_has_another() {
    let mut test = heard_to_the_end();
    test.play(1);
    test.press(Button::Pause);
    test.open(1, 0);
    test.press_in(1, Button::Play);
    test.settle();
    assert_eq!((test.held(), &test.shown.state, test.shown.seconds), (Some(0), &State::Playing, 0.0));
}

/// Another device heard it to its end, and the paused player is in the middle.
#[test]
fn an_end_that_arrives_starts_over() {
    for is_partial in [true, false] {
        for is_loaded in [true, false] {
            let mut test = collection(&[Audio, Audio]);
            test.install_words(test.entries[0], words(is_partial, 1.0));
            test.play_at(0, 30.0, false);
            if !is_loaded {
                test.library().store().unwrap();
                test.machine = Machine::new();
                test.player = Player::default();
                test.send(Event::Launched);
            }
            test.arrive(0, if is_partial { WORDS[1] } else { END }, Some(LENGTH), 60_000);
            test.tell();
            test.press(Button::Play);
            test.settle();
            let shown = (test.held(), &test.shown.state, test.shown.seconds);
            assert_eq!(shown, (Some(0), &State::Playing, 0.0), "{is_partial} {is_loaded}");
        }
    }
}

#[test]
fn a_skip_before_the_audio_is_loaded_is_noted_where_it_led() {
    for (skips, start) in [(vec![20.0], 20.0), (vec![-20.0], 0.0), (vec![-20.0, 20.0], 20.0), (vec![20.0, 20.0], 40.0)]
    {
        let mut test = heard_to_the_end();
        test.open(1, 0);
        for &seconds in &skips {
            test.press_in(1, Button::Skip(seconds));
        }
        test.settle();
        assert_eq!((test.shown.seconds, test.saved(0)), (start, start), "{skips:?}");
    }
}

/// The words cannot say where in the rest of the text the sound is.
#[test]
fn reading_in_the_rest_keeps_the_sound_there_for_the_next_launch() {
    for is_loaded in [true, false] {
        let mut test = collection(&[Audio]);
        test.install_words(test.entries[0], words(true, 1.0));
        test.tell();
        test.play_at(0, 72.5, false);
        if !is_loaded {
            test.relaunch();
            test.library().store().unwrap();
            test.machine = Machine::new();
            test.player = Player::default();
            test.send(Event::Launched);
            test.open(100, 0);
        }
        test.read(100, 0, WORDS[3]);
        test.settle();
        assert_eq!((test.shown.seconds, test.entry(0).place), (72.5, Some(WORDS[3])));
        test.relaunch();
        assert_eq!((test.shown.seconds, test.entry(0).place), (72.5, Some(WORDS[3])));
        // Back in the timed text it is the word again.
        test.open(1, 0);
        test.read(1, 0, WORDS[1]);
        test.relaunch();
        assert_eq!((test.shown.seconds, test.entry(0).place), (25.0, Some(WORDS[1])));
    }
}

#[test]
fn a_place_that_arrives_moves_an_open_text_that_does_not_sound() {
    for (first, second) in [(Silent, Silent), (Silent, Audio), (Audio, Audio)] {
        let mut test = collection(&[first, second]);
        if second == Audio {
            // The player has another entry.
            test.play(1);
            test.press(Button::Pause);
        }
        test.open(1, 0);
        test.arrive(0, WORDS[2], None, 60_000);
        test.tell();
        let place = test.place(0, WORDS[2]);
        assert_eq!(test.reader(1).go.as_ref().map(|go| &go.place), Some(&place));
        // What the user reads here is no arrival, also for another reader of the text.
        test.open(2, 0);
        test.read(2, 0, WORDS[1]);
        assert_eq!(test.reader(1).go.as_ref().map(|go| &go.place), Some(&place));
        assert_eq!(test.reader(2).go, None);
    }
}

/// Nothing was heard while it waited, so the pause gives way to the other device.
#[test]
fn a_place_that_arrived_while_the_audio_was_awaited_is_taken_on_a_pause() {
    let mut test = collection(&[Silent]);
    test.open(1, 0);
    test.press_in(1, Button::Play);
    test.arrive(0, WORDS[2], None, 60_000);
    test.tell();
    test.press_in(1, Button::Pause);
    test.install(test.entries[0], 1.0);
    test.tell();
    test.settle();
    assert_eq!((&test.shown.state, test.shown.seconds), (&State::Paused, 50.0));
}

#[test]
fn a_reader_that_was_opened_while_the_library_could_not_be_read_is_there() {
    let mut test = collection(&[Audio]);
    let place = test.place(0, 0);
    test.shelf.fails.set(true);
    test.in_reader(1, ReaderEvent::Opened { book: None, place, is_chosen: false });
    test.shelf.fails.set(false);
    test.press_in(1, Button::Play);
    test.settle();
    assert_eq!((test.held(), &test.shown.state), (Some(0), &State::Playing));
}

/// The app goes back to where the link was, and Play begins there.
#[test]
fn a_place_that_arrives_during_a_link_leaves_the_one_before_it() {
    let mut test = collection(&[Audio, Audio]);
    test.play(1);
    test.open(1, 0);
    test.read(1, 0, WORDS[1]);
    test.in_reader(1, ReaderEvent::LinkFollowed);
    test.arrive(0, WORDS[3], Some(75.0), 60_000);
    test.tell();
    test.in_reader(1, ReaderEvent::WentBack(test.place(0, WORDS[1])));
    test.press_in(1, Button::Play);
    test.settle();
    assert_eq!((test.held(), test.shown.seconds), (Some(0), 25.0));
}

#[test]
fn the_text_goes_where_an_early_skip_led() {
    let mut test = heard_to_the_end();
    test.open(1, 0);
    test.press_in(1, Button::Skip(-20.0));
    test.settle();
    let reader = test.reader(1);
    assert_eq!(reader.go.as_ref().map(|go| go.place.offset), Some(0));
    assert!(reader.along.as_ref().is_none_or(|along| along.start == 0), "{:?}", reader.along);
}

#[test]
fn what_is_read_after_an_early_skip_decides() {
    for is_opened in [false, true] {
        for is_loaded in [true, false] {
            let mut test = collection(&[Audio]);
            test.arrive(0, END, Some(LENGTH), 0);
            test.tell();
            test.open(1, 0);
            if is_loaded {
                test.settle();
            }
            test.press_in(1, Button::Skip(-20.0));
            let place = test.place(0, WORDS[3]);
            test.in_reader(1, if is_opened { ReaderEvent::ChapterOpened(place) } else { ReaderEvent::ReadTo(place) });
            let noted = test.saved(0);
            test.settle();
            assert_eq!(test.shown.seconds, 75.0, "{is_opened} {is_loaded}");
            assert_eq!(test.saved(0), if is_opened { noted } else { 75.0 });
        }
    }
}

#[test]
fn awaited_audio_does_not_take_a_place_that_was_kept_to_its_last_word() {
    for is_told in [true, false] {
        let mut test = book(&[Silent, Audio]);
        test.open(1, 0);
        test.read(1, 0, WORDS[3]);
        test.press_in(1, Button::Play);
        test.arrive(0, 0, None, 60_000);
        test.tell();
        test.install_words(test.entries[0], words(true, 1.0));
        if !is_told {
            // Play finds it first.
            test.press_in(1, Button::Play);
        }
        test.tell();
        test.settle();
        assert_eq!((&test.shown.state, test.shown.seconds), (&State::Playing, 25.0));
        assert_eq!((test.entry(0).place, test.book_place()), (Some(WORDS[3]), Some((0, WORDS[3]))), "{is_told}");
    }
}

#[test]
fn a_place_that_arrives_in_the_rest_moves_the_text_also_when_the_sound_stays() {
    for seconds in [72.5, 60.0] {
        let mut test = collection(&[Audio]);
        test.install_words(test.entries[0], words(true, 1.0));
        test.tell();
        test.play_at(0, 72.5, false);
        test.arrive(0, WORDS[3], Some(seconds), 60_000);
        test.tell();
        test.settle();
        assert_eq!(test.shown.seconds, seconds);
        let reader = test.reader(100);
        assert_eq!(reader.go.as_ref().map(|go| go.place.offset), Some(WORDS[3]));
        assert_eq!(reader.along.as_ref().map(|along| along.start), Some(WORDS[3]));
    }
}

#[test]
fn early_skips_that_cancel_out_are_noted_too() {
    let mut test = heard_to_the_end();
    test.open(1, 0);
    test.press_in(1, Button::Skip(20.0));
    test.press_in(1, Button::Skip(-20.0));
    test.settle();
    assert_eq!((test.shown.seconds, test.saved(0)), (0.0, 0.0));
}

/// Nobody knows yet that it was heard to its end.
#[test]
fn reading_in_the_rest_holds_when_the_text_is_closed_before_the_audio_is_loaded() {
    let mut test = heard_to_the_end();
    test.open(1, 0);
    test.read(1, 0, WORDS[3]);
    test.in_reader(1, ReaderEvent::Closed);
    test.open(2, 0);
    test.press_in(2, Button::Play);
    test.settle();
    assert_eq!((&test.shown.state, test.shown.seconds), (&State::Playing, 25.0));
}

#[test]
fn a_place_that_arrives_with_the_audio_after_a_pause_is_later_than_the_tap() {
    for is_told_once in [true, false] {
        let mut test = collection(&[Silent]);
        test.open(1, 0);
        test.in_reader(1, ReaderEvent::WordTapped(test.place(0, WORDS[1])));
        test.press_in(1, Button::Pause);
        test.arrive(0, WORDS[3], None, 60_000);
        if !is_told_once {
            test.tell();
        }
        test.install(test.entries[0], 1.0);
        test.tell();
        test.press_in(1, Button::Play);
        test.settle();
        assert_eq!((&test.shown.state, test.shown.seconds), (&State::Playing, 75.0), "{is_told_once}");
    }
}

#[test]
fn places_that_arrive_in_two_chapters_take_the_text_to_that_of_the_book() {
    let mut test = book(&[Audio, Audio]);
    test.play_at(0, 30.0, false);
    test.arrive(0, WORDS[2], Some(50.0), 60_000);
    test.arrive(1, WORDS[1], Some(25.0), 61_000);
    // The app is told of both at once.
    let told = std::mem::take(&mut *test.told.0.lock().unwrap());
    let mut all = Changes::default();
    for changes in told {
        all.entries.extend(changes.entries);
        all.places.extend(changes.places);
        all.folder_places.extend(changes.folder_places);
    }
    test.send(Event::LibraryChanged(all));
    test.settle();
    assert_eq!(test.held(), Some(1));
    let place = test.place(1, WORDS[1]);
    assert_eq!(test.reader(100).go.as_ref().map(|go| &go.place), Some(&place));
}

#[test]
fn the_text_is_at_the_start_after_an_end_that_arrived_in_any_order() {
    for is_loaded in [true, false] {
        let mut test = collection(&[Audio]);
        test.play_at(0, 30.0, false);
        test.relaunch();
        if !is_loaded {
            test.machine = Machine::new();
            test.player = Player::default();
            test.send(Event::Launched);
        }
        test.open(1, 0);
        test.arrive(0, END, Some(LENGTH), 60_000);
        test.tell();
        test.settle();
        let reader = test.reader(1);
        assert_eq!((test.shown.seconds, reader.go.as_ref().map(|go| go.place.offset)), (0.0, Some(0)), "{is_loaded}");
        assert!(reader.along.as_ref().is_none_or(|along| along.start == 0), "{is_loaded}: {:?}", reader.along);
    }
}

#[test]
fn a_kept_start_of_a_collection_is_its_first_word() {
    for arrives in [true, false] {
        let mut test = collection(&[Silent]);
        test.open(1, 0);
        test.read(1, 0, 0);
        test.press_in(1, Button::Play);
        if arrives {
            test.arrive(0, WORDS[2], None, 60_000);
            test.tell();
        }
        let late =
            even_words(0.5).into_iter().map(|word| TimedWord { start: word.start + 5.0, end: word.end + 5.0, ..word });
        test.install_words(test.entries[0], late.collect());
        test.tell();
        test.settle();
        assert_eq!(test.shown.seconds, 5.0, "{arrives}");
    }
}
