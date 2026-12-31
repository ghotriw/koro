//! Several readers, what their buttons do, and links.

use super::*;

#[test]
fn a_reader_opens_following_where_the_sound_is() {
    let mut test = book(&[Audio, Audio]);
    test.play_at(0, 30.0, true);
    // While its book plays, also when the noted place is behind.
    test.open(1, 0);
    assert!(test.reader(1).follows);
    test.open_chosen(2, 1);
    assert!(!test.reader(2).follows);
    assert_eq!((test.held(), test.shown.seconds), (Some(0), 30.0));

    test.press(Button::Pause);
    test.open(3, 0);
    assert!(test.reader(3).follows);
    // At another place, or of another text.
    let place = test.place(0, WORDS[3]);
    test.in_reader(4, ReaderEvent::Opened { book: Some(test.folder), place, is_chosen: false });
    assert!(!test.reader(4).follows);
    // What was only opened leads nobody.
    let mut test = book(&[Audio]);
    test.open(1, 0);
    test.open(2, 0);
    assert!(!test.reader(1).follows && !test.reader(2).follows);
}

#[test]
fn play_in_a_reader_that_follows_goes_on_and_in_a_free_one_starts_where_it_is() {
    let mut test = book(&[Audio, Audio, Audio]);
    test.play_at(0, 30.0, false);
    assert!(test.reader(100).follows);
    test.press_in(100, Button::Play);
    assert_eq!((test.held(), test.shown.seconds), (Some(0), 30.0));

    // Another window reads elsewhere, which moves nothing while the book plays.
    test.open_chosen(1, 2);
    assert_eq!((test.reader(1).entry, test.reader(1).controls_sound), (test.entries[2], false));
    // Its bar is that of its own chapter.
    test.press_in(1, Button::Pause);
    test.press_in(1, Button::Next);
    assert_eq!((test.held(), test.shown.is_wanted), (Some(0), true));
    test.press_in(1, Button::Play);
    assert_eq!((test.held(), test.shown.seconds, test.reader(1).follows), (Some(2), 0.0, true));
    assert!(test.reader(100).follows);
}

#[test]
fn reading_on_a_pause_frees_the_reader_and_a_button_takes_it_back() {
    let seek = |test: &Test| Button::Seek { entry: test.entries[1], to: Target::Seconds(10.0) };
    let buttons: [fn(&Test) -> Button; 5] =
        [|_| Button::Play, |_| Button::Skip(10.0), seek, |_| Button::Next, |_| Button::Previous];
    for button in buttons {
        let mut test = book(&[Audio, Audio, Audio]);
        let button = button(&test);
        test.play_at(1, 0.0, false);
        test.read(101, 1, 1);
        assert!(!test.reader(101).follows);
        test.press_in(101, button.clone());
        assert!(test.reader(101).follows, "{button:?}");
        // Playing, the word says where the text goes.
        assert_eq!(test.reader(101).go.is_some(), button != Button::Play, "{button:?}");
    }
}

#[test]
fn a_tapped_word_plays_and_is_followed() {
    let mut test = book(&[Audio, Audio]);
    test.open(1, 0);
    test.in_reader(1, ReaderEvent::WordTapped(test.place(1, WORDS[2] + 3)));
    test.settle();
    assert_eq!((test.held(), test.shown.seconds, &test.shown.state), (Some(1), 50.0, &State::Playing));
    assert!(test.reader(1).follows);
    assert_eq!(test.book_place(), Some((1, WORDS[2])));
    // Between two words there is nothing to play.
    test.in_reader(1, ReaderEvent::WordTapped(test.place(1, 5)));
    assert_eq!(test.shown.seconds, 50.0);
    // In the chapter that plays it is noted at once as well.
    test.in_reader(1, ReaderEvent::WordTapped(test.place(1, 0)));
    assert_eq!((test.shown.seconds, test.saved(1)), (0.0, 0.0));
}

#[test]
fn the_mini_player_moves_the_paused_text() {
    let mut test = book(&[Audio, Audio]);
    test.play_at(0, 30.0, true);
    test.press(Button::Skip(5.0));
    assert_eq!(test.reader(100).go, None);
    test.press(Button::Pause);
    test.press(Button::Skip(30.0));
    let go = test.reader(100).go.clone().unwrap();
    assert_eq!(go.place, test.place(0, WORDS[2]));
    test.press_at(Source::System, Button::Next);
    let next = test.reader(100).go.clone().unwrap();
    assert!(next.number > go.number);
    assert_eq!(next.place, test.place(1, 0));
}

#[test]
fn two_readers_of_a_book_differ() {
    let mut test = book(&[Audio, Audio]);
    test.play_at(0, 30.0, false);
    test.open(1, 0);
    test.read(1, 1, WORDS[1]);
    assert_eq!((test.reader(1).follows, test.reader(100).follows), (false, true));
    // The sound goes where the user reads. The other text stays where it is.
    assert_eq!((test.held(), &test.reader(100).go), (Some(1), &None));
    test.press_in(100, Button::Skip(10.0));
    assert!(test.reader(100).go.is_some() && test.reader(1).go.is_none());
    assert!(!test.reader(1).follows);
}

/// A reader of an entry shows that entry, whatever plays after it.
#[test]
fn a_reader_of_an_entry_is_told_that_the_sound_went_on() {
    let mut test = collection(&[Audio, Audio]);
    test.play(0);
    test.end();
    let reader = test.reader(100);
    assert_eq!((reader.follows, reader.controls_sound, reader.entry), (true, false, test.entries[0]));
    // The app shows the entry that plays, in the same reader.
    test.open(100, 1);
    assert!(test.reader(100).follows && test.reader(100).controls_sound);
    assert_eq!(test.shown.readers.len(), 1);
}

#[test]
fn a_reader_without_the_sound_has_a_place_of_its_own() {
    let mut test = collection(&[Audio, Audio]);
    test.open(1, 1);
    test.read(1, 1, WORDS[1]);
    test.play(0);
    assert_eq!(test.reader(1).seconds, 25.0);
    test.press_in(1, Button::Skip(10.0));
    test.press_in(1, Button::Skip(10.0));
    assert_eq!((test.held(), test.shown.is_wanted, test.reader(1).seconds), (Some(0), true, 45.0));
    assert_eq!((test.reader(1).duration, test.reader(1).share), (Some(LENGTH), 0.45));
    // Nobody knows its length yet, so it ends with its words.
    test.press_in(1, Button::Skip(500.0));
    assert_eq!(test.reader(1).seconds, LENGTH);
    test.seek_in(1, Target::Seconds(60.0));
    // It is not noted before it plays.
    assert_eq!(test.saved(1), 25.0);
    test.press_in(1, Button::Play);
    assert_eq!((test.held(), test.shown.seconds, test.shown.is_wanted), (Some(1), 60.0, true));
}

#[test]
fn a_skip_in_a_text_that_was_only_opened_counts_from_the_place_read_to() {
    let mut test = collection(&[Audio]);
    test.open(1, 0);
    test.settle();
    test.read(1, 0, WORDS[2]);
    test.press_in(1, Button::Skip(5.0));
    test.press_in(1, Button::Skip(5.0));
    assert_eq!((test.shown.seconds, test.has_mini_player()), (60.0, false));
}

#[test]
fn the_reader_shown_last_gets_the_player() {
    let mut test = collection(&[Audio, Audio, Audio]);
    test.play(2);
    test.in_reader(102, ReaderEvent::Closed);
    test.open(1, 0);
    test.open(2, 1);
    test.in_reader(1, ReaderEvent::Shown);
    test.press(Button::Close);
    assert_eq!(test.held(), Some(0));
}

/// A chapter outside the flow over its book.
#[test]
fn an_auxiliary_chapter_plays_and_moves_no_place_of_the_book() {
    let mut test = book(&[Audio, Auxiliary]);
    test.open(1, 0);
    test.open(2, 1);
    test.press_in(2, Button::Play);
    test.settle();
    test.listen(30);
    assert_eq!((test.held(), test.book_place()), (Some(1), None));
    assert_eq!((test.reader(2).controls_sound, test.reader(1).controls_sound), (true, false));
    // Its end is not the end of the book.
    test.end();
    assert_eq!((&test.shown.state, test.book_place()), (&State::Finished, None));
}

// Links.

#[test]
fn a_reader_that_followed_a_link_stays_there_while_the_sound_goes_on() {
    let mut test = book(&[Audio, Audio]);
    test.play_at(0, 30.0, true);
    test.in_reader(100, ReaderEvent::LinkFollowed);
    test.read(100, 1, WORDS[2]);
    let reader = test.reader(100);
    assert!(reader.is_away && reader.follows && reader.controls_sound);
    assert_eq!((test.shown.seconds, test.entry(1).place), (30.0, None));
    // Its bar controls the sound.
    test.press_in(100, Button::Pause);
    test.press_in(100, Button::Skip(10.0));
    assert_eq!((test.shown.seconds, &test.reader(100).go), (40.0, &None));
    test.press_in(100, Button::Play);
    assert_eq!((test.held(), test.shown.seconds), (Some(0), 40.0));
    assert!(test.reader(100).is_away);
    test.in_reader(100, ReaderEvent::WentBack(test.place(0, WORDS[1])));
    assert!(test.reader(100).follows && !test.reader(100).is_away);
}

#[test]
fn a_tapped_word_ends_a_link() {
    let mut test = book(&[Audio, Audio]);
    test.play_at(0, 30.0, true);
    test.in_reader(100, ReaderEvent::LinkFollowed);
    test.in_reader(100, ReaderEvent::WordTapped(test.place(1, WORDS[2])));
    let reader = test.reader(100);
    assert!(reader.follows && !reader.is_away);
    assert_eq!((test.held(), test.shown.seconds), (Some(1), 50.0));
}

#[test]
fn reading_on_after_a_link_on_a_pause_is_reading() {
    let mut test = book(&[Audio, Audio]);
    test.play_at(0, 30.0, false);
    test.in_reader(100, ReaderEvent::LinkFollowed);
    assert_eq!(test.book_place(), Some((0, WORDS[1])));
    test.read(100, 1, WORDS[2]);
    let reader = test.reader(100);
    assert!(!reader.follows && !reader.is_away);
    assert_eq!(test.book_place(), Some((1, WORDS[2])));
    test.press_in(100, Button::Play);
    assert_eq!((test.held(), test.shown.seconds), (Some(1), 50.0));
}

#[test]
fn returning_to_an_intermediate_link_target_is_not_reading_but_plays_there() {
    for paused in [false, true] {
        let mut test = book(&[Audio, Audio, Audio]);
        if paused {
            test.play_at(0, 30.0, false);
        } else {
            test.open(100, 0);
            test.read(100, 0, WORDS[1]);
        }
        test.in_reader(100, ReaderEvent::LinkFollowed);
        test.in_reader(100, ReaderEvent::LinkFollowed);
        test.in_reader(100, ReaderEvent::ReturnedToLink(test.place(1, WORDS[2])));
        assert_eq!(test.book_place(), Some((0, WORDS[1])));
        assert_eq!(test.entry(1).place, None);
        test.press_in(100, Button::Play);
        assert_eq!((test.held(), test.shown.seconds), (Some(1), 50.0));
    }
}

#[test]
fn returning_to_an_intermediate_link_target_after_reading_on_saves_it() {
    let mut test = book(&[Audio, Audio, Audio]);
    test.play_at(0, 30.0, false);
    test.in_reader(100, ReaderEvent::LinkFollowed);
    test.in_reader(100, ReaderEvent::LinkFollowed);
    test.read(100, 2, WORDS[1]);
    assert_eq!(test.book_place(), Some((2, WORDS[1])));
    test.in_reader(100, ReaderEvent::ReturnedToLink(test.place(1, WORDS[2])));
    assert_eq!(test.book_place(), Some((1, WORDS[2])));
    test.press_in(100, Button::Play);
    assert_eq!((test.held(), test.shown.seconds), (Some(1), 50.0));
}

#[test]
fn returning_to_an_intermediate_link_target_while_playing_keeps_the_sound_and_stays_away() {
    let mut test = book(&[Audio, Audio, Audio]);
    test.play_at(0, 30.0, true);
    test.in_reader(100, ReaderEvent::LinkFollowed);
    test.in_reader(100, ReaderEvent::LinkFollowed);
    test.read(100, 2, WORDS[1]);
    test.in_reader(100, ReaderEvent::ReturnedToLink(test.place(1, WORDS[2])));
    assert!(test.reader(100).is_away && test.reader(100).follows && test.shown.is_wanted);
    assert_eq!((test.held(), test.shown.seconds), (Some(0), 30.0));
    assert_eq!(test.book_place(), Some((0, WORDS[1])));
    assert_eq!((test.entry(1).place, test.entry(2).place), (None, None));
}

/// The place where the link was is still the one the user is at.
#[test]
fn back_in_a_free_reader_it_plays_from_before_the_link() {
    let mut test = book(&[Audio, Audio]);
    test.open(1, 0);
    test.read(1, 0, WORDS[2]);
    test.in_reader(1, ReaderEvent::LinkFollowed);
    test.in_reader(1, ReaderEvent::WentBack(test.place(0, WORDS[2])));
    assert!(!test.reader(1).follows);
    test.press_in(1, Button::Play);
    assert_eq!((test.held(), test.shown.seconds), (Some(0), 50.0));
}

/// Without reading on, the exact second stays, and the reader goes on with the sound.
#[test]
fn the_way_back_is_a_place_only_after_reading_on() {
    for reads in [false, true] {
        let mut test = book(&[Audio, Audio]);
        test.play_at(0, 30.0, false);
        test.in_reader(100, ReaderEvent::LinkFollowed);
        if reads {
            test.read(100, 1, WORDS[2]);
        }
        test.in_reader(100, ReaderEvent::WentBack(test.place(0, WORDS[1])));
        assert_eq!(test.book_place(), Some((0, WORDS[1])));
        assert_eq!((test.held(), test.shown.seconds), (Some(0), if reads { 25.0 } else { 30.0 }));
        assert_eq!((test.reader(100).follows, test.reader(100).is_away), (!reads, false));
    }
}

// The highlighted word.

#[test]
fn the_word_is_shown_while_it_is_spoken_and_where_the_sound_rests() {
    let mut test = book(&[Audio]);
    test.open(1, 0);
    test.settle();
    assert_eq!(test.shown.word, None);
    test.press_in(1, Button::Play);
    let word = |test: &Test| test.shown.word.as_ref().map(|word| (word.start, word.end));
    assert_eq!(word(&test), Some((0, 5)));
    test.listen(26);
    assert_eq!(word(&test), Some((6, 10)));
    assert_eq!(test.shown.word.as_ref().unwrap().text, test.entry(0).text);

    // A pause in the silence between two words rests at the one before it.
    let mut words = even_words(1.0);
    words[1].end = 30.0;
    test.install_words(test.entries[0], words);
    test.tell();
    test.settle();
    test.seek(Target::Seconds(40.0));
    assert_eq!(word(&test), None);
    test.press(Button::Pause);
    assert_eq!(word(&test), Some((6, 10)));
}

/// In another window something else begins to play.
#[test]
fn a_reader_that_followed_stays_where_the_sound_left_it() {
    let mut test = collection(&[Audio]);
    let (other, entry) = (test.folder, test.entries[0]);
    test.add_book(&[Audio, Audio, Audio]);
    test.open(1, 0);
    test.press_in(1, Button::Play);
    test.settle();
    test.end();
    test.settle();
    test.seek_in(1, Target::Seconds(60.0));
    test.settle();
    let (book, chapters) = (test.folder, std::mem::replace(&mut test.entries, vec![entry]));
    test.folder = other;
    test.play(0);
    (test.folder, test.entries) = (book, chapters);
    let reader = test.reader(1);
    assert_eq!((reader.entry, reader.seconds, reader.controls_sound), (test.entries[1], 60.0, false));
    test.press_in(1, Button::Play);
    assert_eq!((test.held(), test.shown.seconds, test.book_place()), (Some(1), 60.0, Some((1, WORDS[2]))));
}

#[test]
fn a_reader_of_a_text_without_audio_shows_how_far_it_is_in_the_text() {
    let mut test = collection(&[Audio, Silent]);
    test.play(0);
    test.open(1, 1);
    test.read(1, 1, 11);
    assert_eq!((test.reader(1).duration, test.reader(1).share), (None, 0.5));
}

/// The user moves the slider, and what they had just read or the end of the chapter comes first.
#[test]
fn a_seek_in_another_chapter_than_the_bar_showed_moves_nothing() {
    let offset = |test: &Test| Target::Offset { offset: WORDS[3], text: test.entry(0).text };
    let targets: [fn(&Test) -> Target; 2] = [|_| Target::Seconds(80.0), offset];
    for to in targets {
        let mut test = book(&[Audio, Audio]);
        test.play_at(0, 40.0, false);
        let seek = seek_of(&test, to(&test));
        test.read(100, 1, WORDS[1]);
        assert_eq!(test.reader(100).entry, test.entries[1]);
        let before = (test.held(), test.shown.seconds, test.reader(100).seconds);
        assert_eq!(test.press_in(100, seek), []);
        assert_eq!((test.held(), test.shown.seconds, test.reader(100).seconds), before);

        let mut test = book(&[Audio, Audio]);
        test.play_at(0, 90.0, true);
        test.press(Button::Next);
        test.press(Button::Confirm);
        test.settle();
        assert_eq!((test.held(), test.shown.seconds), (Some(1), 0.0));
        for from in [Source::MiniPlayer, Source::System, Source::Reader(100)] {
            assert_eq!(test.press_at(from, seek_of(&test, to(&test))), []);
        }
        assert_eq!(test.shown.seconds, 0.0);
    }
}

/// A seek in the first chapter.
fn seek_of(test: &Test, to: Target) -> Button {
    Button::Seek { entry: test.entries[0], to }
}

/// Another window plays the first chapter.
#[test]
fn a_free_reader_that_scrolls_on_leaves_the_seconds_of_the_chapter_before() {
    let mut test = book(&[Audio, Audio, Audio]);
    test.play(0);
    test.open_chosen(1, 1);
    test.seek_in(1, Target::Seconds(80.0));
    test.read(1, 2, WORDS[1]);
    let reader = test.reader(1);
    assert_eq!((reader.entry, reader.seconds, reader.share), (test.entries[2], 25.0, 0.25));
    assert_eq!((test.held(), test.entry(2).place), (Some(0), None));
    test.press_in(1, Button::Play);
    assert_eq!((test.held(), test.shown.seconds), (Some(2), 25.0));
}

#[test]
fn a_free_reader_is_back_at_its_place_after_a_link_also_while_the_book_plays_elsewhere() {
    let mut test = book(&[Audio, Audio, Audio]);
    test.play(0);
    test.open_chosen(1, 1);
    test.read(1, 1, WORDS[2]);
    test.in_reader(1, ReaderEvent::LinkFollowed);
    test.read(1, 2, WORDS[3]);
    test.in_reader(1, ReaderEvent::WentBack(test.place(1, WORDS[2])));
    test.press_in(1, Button::Play);
    assert_eq!((test.held(), test.shown.seconds), (Some(1), 50.0));
}

// Where the text goes.

impl Test {
    /// Where the text of the reader goes: the entry, and the range in it.
    fn along(&self, reader: ReaderId) -> Option<(usize, u32, u32)> {
        let along = self.reader(reader).along.as_ref()?;
        let index = self.entries.iter().position(|&entry| entry == along.entry).unwrap();
        assert_eq!(along.text, self.entry(index).text);
        Some((index, along.start, along.end))
    }
}

/// Each word is spoken for half of its time.
fn spaced_words() -> Vec<TimedWord> {
    even_words(1.0).into_iter().map(|word| TimedWord { start: word.start + 12.5, ..word }).collect()
}

#[test]
fn the_text_goes_with_the_word_and_stays_there_in_the_silence_after_it() {
    let mut test = book(&[Silent, Silent]);
    for entry in test.entries.clone() {
        test.install_words(entry, spaced_words());
    }
    test.open(1, 0);
    test.press_in(1, Button::Play);
    test.settle();
    // Nothing is spoken yet, and the chapter is on the screen.
    assert_eq!(test.along(1), None);
    test.report(Report::Time(15.0));
    assert_eq!(test.along(1), Some((0, WORDS[0], 5)));
    test.report(Report::Time(30.0));
    assert_eq!((&test.shown.word, test.along(1)), (&None, Some((0, WORDS[0], 5))));
    // Also when the user has scrolled into another chapter meanwhile.
    test.read(1, 1, WORDS[2]);
    assert_eq!(test.along(1), Some((0, WORDS[0], 5)));
    test.end();
    test.settle();
    // The next chapter begins before its first word.
    assert_eq!((test.held(), &test.shown.word, test.along(1)), (Some(1), &None, Some((1, 0, 1))));
}

#[test]
fn the_text_of_a_reader_that_does_not_follow_stays() {
    let mut test = book(&[Audio, Audio]);
    test.play_at(0, 30.0, true);
    assert_eq!(test.along(100), Some((0, WORDS[1], 10)));
    test.open_chosen(1, 0);
    assert_eq!(test.along(1), None);
    test.in_reader(100, ReaderEvent::LinkFollowed);
    assert_eq!(test.along(100), None);
    // Next ends the link. Where that led nobody knows here, so the text goes to the chapter in any case.
    test.press(Button::Next);
    test.press(Button::Confirm);
    assert_eq!(test.along(100).map(|along| along.0), Some(1));
    test.press(Button::Close);
    assert_eq!(test.along(100), None);
}

#[test]
fn the_text_stays_where_a_chapter_waits_for_its_audio() {
    let mut test = book(&[Silent, Audio]);
    test.open(1, 0);
    test.press_in(1, Button::Play);
    test.read(1, 0, WORDS[2]);
    assert_eq!(test.along(1), Some((0, WORDS[2], WORDS[2] + 1)));
    test.seek_text_in(1, END);
    assert_eq!(test.along(1), Some((0, END - 1, END)));
}

// The bar.

#[test]
fn a_bar_says_what_its_buttons_do() {
    let mut test = book(&[Audio, Audio, Silent]);
    let bar = |test: &Test, id| {
        let reader = test.reader(id);
        (reader.is_wanted, reader.has_audio, reader.can_go_previous, reader.can_go_next)
    };
    test.play(0);
    assert_eq!(bar(&test, 100), (true, true, false, true));
    test.press(Button::Pause);
    assert_eq!(bar(&test, 100), (false, true, false, true));
    // Those of the sound are not for a chapter that is only read.
    test.press(Button::Play);
    test.open_chosen(1, 1);
    test.open_chosen(2, 2);
    assert_eq!(bar(&test, 1), (false, true, false, false));
    assert_eq!(bar(&test, 2), (false, false, false, false));
    test.press_in(2, Button::Play);
    assert_eq!(bar(&test, 2), (true, false, true, false));
}

#[test]
fn the_slider_of_a_text_without_sound_chooses_a_place() {
    let mut test = book(&[Audio, Silent]);
    test.play_at(0, 30.0, true);
    test.open_chosen(1, 1);
    test.seek_text_in(1, WORDS[2]);
    let go = test.reader(1).go.clone().unwrap();
    assert_eq!(go.place, test.place(1, WORDS[2]));
    // The sound plays on, and Play would start there.
    assert_eq!((test.held(), test.shown.is_wanted, test.reader(1).follows), (Some(0), true, false));
    assert_eq!(test.reader(1).share, 0.5);
    test.seek_text_in(1, WORDS[1]);
    assert!(test.reader(1).go.as_ref().unwrap().number > go.number);
    test.press_in(1, Button::Play);
    assert_eq!((test.held(), test.entry(1).place), (Some(1), Some(WORDS[1])));
}

/// The app still shows the text before an edit, and its slider is one of that.
#[test]
fn the_slider_of_an_edited_text_names_the_text_it_was_moved_in() {
    for (is_told, plays) in [(false, false), (true, false), (false, true), (true, true)] {
        let mut test = collection(&[Silent]);
        test.open(1, 0);
        if plays {
            test.press_in(1, Button::Play);
        }
        let before = test.entry(0).text;
        test.edit(test.entries[0], "New: alpha beta gamma delta");
        if is_told {
            test.tell();
        }
        test.seek_in(1, Target::Offset { offset: WORDS[2], text: before.clone() });
        // At the same word, five characters on.
        assert_eq!(test.entry(0).place, Some(WORDS[2] + 5), "{is_told} {plays}");
        if !plays {
            assert_eq!(test.reader(1).go.clone().unwrap().place.text, before);
        }
    }
    // The audio of the new text has no second for a place in the old one.
    let mut test = book(&[Audio]);
    test.play_at(0, 30.0, false);
    let before = TextIdentity { hash: "before".into(), ..test.entry(0).text };
    test.seek(Target::Offset { offset: WORDS[2], text: before });
    assert_eq!(test.shown.seconds, 30.0);
}

/// What failed does not wait at the place for its audio: it stays a failure until Play.
#[test]
fn the_slider_of_what_failed_chooses_a_place() {
    let mut test = book(&[Audio]);
    test.break_audio(0);
    test.play(0);
    assert!(matches!(test.shown.state, State::Failed(_)), "{:?}", test.shown.state);
    test.seek_text_in(100, WORDS[2]);
    assert_eq!(test.reader(100).go.clone().unwrap().place, test.place(0, WORDS[2]));
    assert_eq!(test.entry(0).place, Some(WORDS[2]));
    assert!(matches!(test.shown.state, State::Failed(_)));
}

/// The words of the audio can stop before the text does.
#[test]
fn reading_back_to_the_last_timed_word_leaves_the_rest_without_times() {
    let mut test = collection(&[Audio]);
    test.install_words(test.entries[0], even_words(0.5)[..2].to_vec());
    test.tell();
    test.open(1, 0);
    test.settle();
    test.press_in(1, Button::Skip(60.0));
    test.settle();
    test.read(1, 0, WORDS[1]);
    assert_eq!(test.shown.seconds, 12.5);
    // In the rest nobody knows better, and it stays.
    test.press_in(1, Button::Skip(60.0));
    test.settle();
    test.read(1, 0, WORDS[3]);
    assert_eq!(test.shown.seconds, 72.5);
}

#[test]
fn a_place_read_before_the_audio_is_loaded_is_no_end() {
    let mut test = heard_to_the_end();
    test.read(1, 0, WORDS[2]);
    test.settle();
    assert_eq!((test.shown.seconds, test.saved(0)), (25.0, 25.0));
}

/// A text heard to its end, whose audio is not loaded yet.
fn heard_to_the_end() -> Test {
    let mut test = collection(&[Audio]);
    test.install_words(test.entries[0], even_words(1.0)[..2].to_vec());
    test.arrive(0, WORDS[1], Some(LENGTH), 0);
    test.tell();
    test.open(1, 0);
    assert_eq!(test.shown.seconds, LENGTH);
    test
}

#[test]
fn play_before_the_audio_is_loaded_starts_over_what_was_heard_to_its_end() {
    let mut test = heard_to_the_end();
    test.press_in(1, Button::Play);
    test.settle();
    assert_eq!((&test.shown.state, test.shown.seconds), (&State::Playing, 0.0));
}

#[test]
fn a_place_that_arrives_while_the_audio_loads_does_not_move_what_starts_over() {
    let mut test = heard_to_the_end();
    test.press(Button::Play);
    test.arrive(0, WORDS[1], Some(55.0), 60_000);
    test.tell();
    test.settle();
    assert_eq!((&test.shown.state, test.shown.seconds), (&State::Playing, 0.0));
}
