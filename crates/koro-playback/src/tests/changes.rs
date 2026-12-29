//! The library changes under the player.

use super::*;

#[test]
fn deleting_the_entry_empties_the_player() {
    let mut test = collection(&[Audio, Audio]);
    test.play(0);
    test.library().delete_entry(test.entries[0]).unwrap();
    test.tell();
    assert_eq!((&test.shown.state, test.player.sound.is_none()), (&State::Idle, true));
    assert_eq!(test.library().playing_entry().unwrap(), None);
}

/// Four times slower: the third word is somewhere else.
#[test]
fn new_audio_goes_on_at_the_same_word() {
    for playing in [true, false] {
        let mut test = book(&[Audio]);
        test.play_at(0, 60.0, playing);
        let loads = test.player.loads;
        test.install(test.entries[0], 4.0);
        test.tell();
        assert_eq!((test.held(), test.player.loads, test.shown.is_wanted), (Some(0), loads + 1, playing));
        assert_eq!((test.shown.seconds, test.entry(0).place), (200.0, Some(WORDS[2])));
        assert_eq!(test.book_place(), Some((0, WORDS[2])));
    }
}

/// The last note is up to 15 seconds old, and the seconds of the old audio mean nothing in the new one.
#[test]
fn new_audio_goes_on_at_the_word_that_was_heard_last() {
    let mut test = book(&[Audio]);
    test.play_at(0, 40.0, true);
    test.listen(12);
    assert_eq!(test.saved(0), 40.0);
    test.install(test.entries[0], 4.0);
    test.tell();
    assert_eq!((test.shown.seconds, test.entry(0).place), (200.0, Some(WORDS[2])));
}

#[test]
fn a_place_that_comes_with_new_audio_does_not_move_sound_that_plays() {
    for other in [0, 1] {
        let mut test = book(&[Audio, Audio]);
        test.play_at(0, 30.0, true);
        test.install(test.entries[0], 2.0);
        test.arrive(other, WORDS[3], None, 60_000);
        test.tell();
        assert_eq!((test.held(), test.shown.seconds, test.shown.is_wanted), (Some(0), 50.0, true));
        test.press(Button::Pause);
        assert_eq!(test.book_place(), Some((0, WORDS[1])));
    }
}

/// The library has the new audio, and the player was not told yet. Its seconds mean nothing there.
#[test]
fn a_seek_in_audio_that_was_just_replaced_is_a_place_in_the_text() {
    let mut test = book(&[Audio]);
    test.play_at(0, 10.0, true);
    test.install(test.entries[0], 4.0);
    test.seek(Target::Seconds(60.0));
    assert_eq!((test.entry(0).place, test.book_place()), (Some(WORDS[2]), Some((0, WORDS[2]))));
    test.tell();
    assert_eq!((test.shown.seconds, test.shown.is_wanted), (200.0, true));
}

#[test]
fn audio_that_comes_to_an_open_text_is_loaded_paused() {
    let mut test = collection(&[Silent]);
    test.open(1, 0);
    assert_eq!(test.shown.state, State::Idle);
    test.install(test.entries[0], 1.0);
    test.tell();
    test.settle();
    assert_eq!((test.held(), &test.shown.state, test.has_mini_player()), (Some(0), &State::Paused, false));
}

#[test]
fn an_edit_that_takes_the_audio_stops_and_leaves_the_place() {
    let mut test = collection(&[Audio]);
    test.play_at(0, 60.0, true);
    test.edit(test.entries[0], "New: alpha beta gamma delta");
    test.tell();
    assert_eq!((test.held(), &test.shown.state), (Some(0), &State::Waiting(Waiting::Model)));
    assert!(!test.shown.is_wanted && test.has_mini_player());
    assert_eq!(test.entry(0).place, Some(WORDS[2] + 5));
    assert_eq!(test.shown.share, f64::from(WORDS[2] + 5) / f64::from(END + 5));
    assert_eq!(test.reader(100).go, None);

    // What was only opened goes.
    let mut test = collection(&[Audio]);
    test.open(1, 0);
    test.edit(test.entries[0], "another text");
    test.tell();
    assert_eq!(test.shown.state, State::Idle);
}

#[test]
fn freed_audio_leaves_the_chapter_waiting() {
    let mut test = book(&[Audio]);
    test.play_at(0, 60.0, false);
    test.library().free_audio(test.entries[0]).unwrap();
    test.tell();
    assert_eq!((test.held(), &test.shown.state), (Some(0), &State::Waiting(Waiting::Freed)));
    assert_eq!((test.book_place(), test.shown.share), (Some((0, WORDS[2])), 0.5));
    test.press(Button::Play);
    test.install(test.entries[0], 1.0);
    test.tell();
    // The place is at a word, and the seconds inside it are gone with the player.
    assert_eq!((test.shown.is_wanted, test.shown.seconds), (true, 50.0));
}

/// The new text has words before the chosen one, so its old offset is another word there.
#[test]
fn a_word_tapped_in_a_waiting_text_is_found_after_an_edit_and_with_its_audio() {
    let mut test = collection(&[Silent]);
    test.open(1, 0);
    test.in_reader(1, ReaderEvent::WordTapped(test.place(0, WORDS[2])));
    test.press(Button::Pause);
    test.edit(test.entries[0], "Нове 👋🏽 слово alpha beta gamma delta");
    let before = "Нове 👋🏽 слово ".encode_utf16().count() as u32;
    let words = even_words(1.0).into_iter().map(|word| TimedWord {
        start_offset: word.start_offset + before,
        end_offset: word.end_offset + before,
        ..word
    });
    // Both are told at once.
    test.install_words(test.entries[0], words.collect());
    test.tell();
    assert_eq!((test.entry(0).place, test.shown.seconds), (Some(before + WORDS[2]), 50.0));
    assert!(!test.shown.is_wanted);
}

#[test]
fn a_place_of_the_book_that_comes_with_new_audio_is_taken() {
    let mut test = book(&[Audio, Audio]);
    test.play_at(0, 30.0, false);
    test.install(test.entries[0], 2.0);
    test.arrive(1, WORDS[2], None, 60_000);
    test.tell();
    assert_eq!((test.held(), test.shown.seconds, test.shown.is_wanted), (Some(1), 50.0, false));
}

/// The app tells of reading in the old text after the new one is stored.
#[test]
fn a_place_read_to_in_the_old_text_moves_with_the_edit() {
    let mut test = collection(&[Silent]);
    test.open(1, 0);
    let place = test.place(0, WORDS[2]);
    test.edit(test.entries[0], "New: alpha beta gamma delta");
    test.in_reader(1, ReaderEvent::ReadTo(place.clone()));
    assert_eq!(test.entry(0).place, Some(WORDS[2] + 5));
    test.edit(test.entries[0], "something else");
    test.edit(test.entries[0], "something new");
    let before = test.entry(0).place;
    test.in_reader(1, ReaderEvent::ReadTo(place));
    assert_eq!(test.entry(0).place, before);
    assert_eq!(test.shown.state, State::Idle);
}

#[test]
fn an_edit_of_a_recorded_text_keeps_the_seconds() {
    let mut test = collection(&[Silent]);
    let entry = test.entries[0];
    let file = test.root.path().join("recording.m4a");
    std::fs::write(&file, "recording").unwrap();
    let origin = AudioOrigin::UserFile { name: "recording.m4a".into() };
    let audio = NewAudio { file, origin, text: test.entry(0).text, words: even_words(1.0) };
    test.library().install_audio(entry, audio).unwrap();
    test.play_at(0, 60.0, true);
    test.listen(3);
    let loads = test.player.loads;
    test.edit(entry, "New: alpha beta gamma delta");
    test.tell();
    assert_eq!((test.shown.seconds, test.shown.is_wanted, test.player.loads), (63.0, true, loads));
    assert_eq!(test.shown.word.as_ref().map(|word| word.start), Some(WORDS[2] + 5));
    test.press(Button::Pause);
    assert_eq!((test.saved(0), test.entry(0).place), (63.0, Some(WORDS[2] + 5)));

    // The end is still the end of the same audio, also before the edit is told.
    test.press(Button::Play);
    test.edit(entry, "Newer: alpha beta gamma delta");
    test.end();
    assert_eq!((&test.shown.state, test.is_finished(0)), (&State::Finished, true));
}

/// The words of the new audio are elsewhere, and the player still has the old one.
#[test]
fn a_word_tapped_before_the_player_knows_of_new_audio_plays_in_the_new_one() {
    for playing in [true, false] {
        let mut test = book(&[Audio]);
        test.play_at(0, 60.0, playing);
        test.install(test.entries[0], 4.0);
        test.in_reader(100, ReaderEvent::WordTapped(test.place(0, WORDS[1])));
        let file = test.library().track(test.entries[0]).unwrap().unwrap().file().cloned();
        assert_eq!(test.player.sound.as_ref().unwrap().file, file);
        assert_eq!((test.shown.seconds, test.entry(0).place), (100.0, Some(WORDS[1])));
        test.tell();
        assert_eq!((test.shown.seconds, test.shown.is_wanted), (100.0, true));
    }
}

#[test]
fn reading_and_play_find_new_audio_that_the_player_does_not_know_of() {
    let mut test = book(&[Audio]);
    test.play_at(0, 60.0, false);
    test.install(test.entries[0], 4.0);
    test.read(100, 0, WORDS[1]);
    assert_eq!((test.shown.seconds, test.saved(0)), (100.0, 100.0));
    test.install(test.entries[0], 1.0);
    // Nothing is told of it after Play either.
    test.stores = false;
    test.press_in(100, Button::Play);
    assert_eq!((test.shown.seconds, test.shown.is_wanted), (25.0, true));
}

#[test]
fn a_reader_that_was_moved_is_at_the_same_word_of_new_audio() {
    for is_told in [true, false] {
        let mut test = collection(&[Audio, Audio]);
        test.play(1);
        test.open(1, 0);
        test.seek_in(1, Target::Seconds(60.0));
        test.install(test.entries[0], 4.0);
        if is_told {
            test.tell();
            assert_eq!(test.reader(1).seconds, 200.0);
        }
        test.press_in(1, Button::Play);
        assert_eq!((test.held(), test.shown.seconds), (Some(0), 200.0));
    }
    // In another text there is no such word.
    let mut test = collection(&[Audio, Audio]);
    test.play(1);
    test.open(1, 0);
    test.seek_in(1, Target::Seconds(60.0));
    test.edit(test.entries[0], "another text");
    test.tell();
    assert_eq!(test.reader(1).seconds, 0.0);
}

/// The player was not told of the new audio yet. What it has goes on at the last word that was heard.
#[test]
fn the_end_of_audio_that_was_replaced_is_not_the_end_of_the_new_one() {
    let mut test = book(&[Audio, Audio]);
    test.play_at(0, 90.0, true);
    test.install(test.entries[0], 4.0);
    test.end();
    assert_eq!((test.held(), test.shown.seconds, test.shown.is_wanted), (Some(0), 300.0, true));
    assert!(!test.is_finished(0));

    let mut test = collection(&[Audio, Audio]);
    test.play_at(0, 90.0, true);
    test.edit(test.entries[0], "alpha beta gamma delta and much more");
    test.end();
    assert_eq!((test.held(), test.is_finished(0), test.is_finished(1)), (Some(0), false, false));
    assert!(matches!(test.shown.state, State::Waiting(_)));
}

/// The player learns of the new audio only after the user has moved in the old one, which was never played.
#[test]
fn a_skip_before_the_first_play_is_kept_when_other_audio_came() {
    let mut test = book(&[Audio]);
    test.open(1, 0);
    test.settle();
    test.press(Button::Skip(60.0));
    test.settle();
    assert_eq!(test.shown.word.as_ref().map(|word| word.start), Some(11));
    test.install_words(test.entries[0], even_words(0.5));
    test.press(Button::Skip(-20.0));
    test.press(Button::Play);
    test.settle();
    test.tell();
    test.settle();
    assert_eq!((&test.shown.state, test.shown.word.as_ref().map(|word| word.start)), (&State::Playing, Some(6)));
}
