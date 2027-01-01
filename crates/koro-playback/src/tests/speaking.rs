//! The tests of koro-swift for speech in books and outside them, and those of what is new here. A word is spoken in 2
//! seconds, and a sentence is a group.

use super::*;

const LONG: &str = "One two three. Four five six. Seven eight nine.";
/// Where its sentences begin.
const SENTENCES: [u32; 3] = [0, 15, 30];

fn spoken(chapters: &[Chapter]) -> Test {
    let mut test = book(chapters);
    test.speaks();
    test
}

fn long(text: &str) -> Test {
    let mut test = collection(&[Silent]);
    test.edit(test.entries[0], text);
    test.tell();
    test.speaks();
    test
}

fn voice(name: &str, speed: f64) -> Speech {
    Speech { voice: name.into(), speed }
}

impl Test {
    fn play_from(&mut self, index: usize, offset: u32) {
        self.start_from(index, offset);
        self.settle();
    }

    fn start_from(&mut self, index: usize, offset: u32) {
        let place = self.place(index, offset);
        let reader = 100 + index as u64;
        self.in_reader(reader, ReaderEvent::Opened { book: self.book_id(index), place, is_chosen: true });
        self.press_in(reader, Button::Play);
    }

    fn offset(&self) -> Option<u32> {
        self.shown.word.as_ref().map(|word| word.start)
    }

    /// Only the first `count` groups are made, and the engine is still at it.
    fn make_groups(&mut self, count: usize) -> u64 {
        let number = self.player.makes.remove(0);
        speak(&self.machine.speeches().made_by(number).unwrap(), number, count);
        number
    }

    /// The user chooses a recording, or takes it back.
    fn choose_file(&self, index: usize, is_chosen: bool) {
        let entry = self.entries[index];
        if is_chosen {
            let file = tempfile::NamedTempFile::new().unwrap();
            let format = RecordingFormat { tempo: 1.0, bit_rate: 64_000, is_stereo: false };
            self.library().choose_file(entry, file.path(), "mine.mp3", format, None).unwrap();
        } else {
            self.library().forget_file(entry).unwrap();
        }
    }
}

// Playing.

#[test]
fn play_speaks_from_the_chosen_word() {
    let mut test = spoken(&[Silent, Silent]);
    test.start_from(0, 11);
    assert_eq!((&test.shown.state, test.offset()), (&State::Preparing, Some(11)));
    assert_eq!((test.player.makes.len(), test.shown.can_seek, test.shown.can_skip), (1, false, true));
    test.settle();
    assert_eq!((&test.shown.state, test.shown.seconds, test.offset()), (&State::Playing, 4.0, Some(11)));
    assert_eq!((test.shown.duration, test.shown.share), (None, 0.5));
    assert_eq!(test.book_place(), Some((0, 11)));
    let old = test.speech();
    test.start_from(1, 0);
    assert_eq!((test.held(), test.offset()), (Some(1), None));
    assert!(!Arc::ptr_eq(&old, &test.speech()));
    assert_eq!(test.library().playing_entry().unwrap(), Some(test.entries[1]));
}

#[test]
fn nothing_is_made_before_play() {
    let mut test = spoken(&[Silent]);
    test.open(1, 0);
    assert_eq!(test.shown.state, State::Idle);
    test.play_from(0, 6);
    test.press(Button::Pause);
    test.relaunch();
    test.speaks();
    assert_eq!((&test.shown.state, test.held()), (&State::Paused, Some(0)));
    assert!(test.player.makes.is_empty() && test.player.sound.is_none() && test.shown.can_skip);
    test.press(Button::Play);
    test.settle();
    assert_eq!((&test.shown.state, test.offset()), (&State::Playing, Some(6)));
}

#[test]
fn an_entry_is_spoken_in_the_voice_of_the_app_and_a_book_in_its_own() {
    let mut test = collection(&[Silent]);
    test.speaks();
    test.play(0);
    assert_eq!(test.speech().speech, voice("phonon:Teddy", 1.0));

    let mut test = spoken(&[Silent]);
    test.library().set_speech(test.folder, voice("phonon:Alfie", 1.1)).unwrap();
    test.tell();
    test.play_from(0, 11);
    let speech = test.speech();
    assert_eq!(speech.speech, voice("phonon:Alfie", 1.1));
    test.send(Event::VoiceChosen(voice("phonon:Zoey", 1.0)));
    assert!(Arc::ptr_eq(&speech, &test.speech()));
}

#[test]
fn another_voice_goes_on_at_the_spoken_word() {
    let mut test = collection(&[Silent]);
    test.speaks();
    test.play(0);
    test.listen(5);
    test.send(Event::VoiceChosen(voice("phonon:Zoey", 1.2)));
    assert_eq!((&test.shown.state, test.offset()), (&State::Preparing, Some(11)));
    assert_eq!(test.entry(0).place, Some(11));
    test.settle();
    assert_eq!((test.speech().speech.speed, test.offset()), (1.2, Some(11)));
    assert_eq!(test.shown.state, State::Playing);

    // On a pause it is made with the next Play.
    test.press(Button::Pause);
    test.send(Event::VoiceChosen(voice("phonon:Alfie", 1.0)));
    assert_eq!((&test.shown.state, test.player.sound.is_some()), (&State::Paused, false));
    test.press(Button::Play);
    test.settle();
    assert_eq!((test.speech().speech.voice.as_str(), test.offset()), ("phonon:Alfie", Some(11)));
}

#[test]
fn a_voice_without_a_model_waits_for_it() {
    let mut test = book(&[Silent]);
    test.start(0);
    assert_eq!((&test.shown.state, test.shown.is_wanted), (&State::Waiting(Waiting::Model), true));
    test.send(Event::EnginesChanged(vec!["other".into()]));
    assert_eq!(test.shown.state, State::Waiting(Waiting::Model));
    test.speaks();
    test.settle();
    assert_eq!(test.shown.state, State::Playing);

    // A voice that is chosen while it plays can be without one too.
    test.library().set_speech(test.folder, voice("other:One", 1.0)).unwrap();
    test.listen(5);
    test.tell();
    assert_eq!((&test.shown.state, test.entry(0).place), (&State::Waiting(Waiting::Model), Some(11)));
    test.send(Event::EnginesChanged(vec!["other".into()]));
    test.settle();
    assert_eq!((&test.shown.state, test.offset()), (&State::Playing, Some(11)));

    // One that comes on a pause starts nothing.
    let mut test = book(&[Silent]);
    test.start(0);
    test.press(Button::Pause);
    test.speaks();
    assert_eq!((&test.shown.state, test.player.makes.len()), (&State::Paused, 0));
    test.press(Button::Play);
    test.settle();
    assert_eq!(test.shown.state, State::Playing);
}

/// Such as one of nothing but asterisks.
#[test]
fn a_chapter_that_makes_no_sound_is_over_at_once() {
    let mut test = spoken(&[Silent, Silent]);
    test.start(0);
    let number = test.player.makes.remove(0);
    test.speech().buffer().complete(number, END, vec![]).unwrap();
    test.send(Event::Sound { number, report: Report::Made });
    assert_eq!(test.speech().buffer().take(None, 1), Taken::End);
    test.report(Report::Loaded(None));
    test.end();
    test.settle();
    assert_eq!((test.held(), &test.shown.state), (Some(1), &State::Playing));
}

#[test]
fn a_chapter_without_text_waits_for_no_model() {
    let mut test = spoken(&[Picture, Silent]);
    test.start(0);
    assert_eq!(test.shown.state, State::Waiting(Waiting::NoText));
    assert!(!test.shown.can_skip && test.shown.can_go_next);
    test.press(Button::Next);
    test.settle();
    assert_eq!((test.held(), &test.shown.state), (Some(1), &State::Playing));
}

#[test]
fn a_chapter_opened_while_the_model_is_awaited_is_noted_once_it_is_spoken() {
    let mut test = book(&[Silent, Silent]);
    test.start(0);
    test.in_reader(100, ReaderEvent::ChapterOpened(test.place(0, 11)));
    assert_eq!(test.book_place(), Some((0, 0)));
    test.speaks();
    test.settle();
    assert_eq!((test.offset(), test.book_place()), (Some(11), Some((0, 11))));
}

#[test]
fn a_skip_back_beyond_the_start_is_the_start() {
    let mut test = spoken(&[Silent]);
    test.play(0);
    test.listen(3);
    test.press(Button::Skip(-10.0));
    test.settle();
    assert_eq!((test.shown.seconds, test.entry(0).place), (0.0, Some(0)));
}

#[test]
fn the_word_is_the_place_also_before_the_player_has_its_sound() {
    let mut test = spoken(&[Silent]);
    test.start_from(0, 11);
    // Its group is there, and nothing was told yet.
    test.make_groups(1);
    test.press(Button::Pause);
    assert_eq!((test.offset(), test.entry(0).place, test.book_place()), (Some(11), Some(11), Some((0, 11))));
}

#[test]
fn only_what_has_no_file_and_no_chosen_one_is_spoken() {
    // Audio that the user removed is made up for, the user's own file is waited for.
    let mut test = spoken(&[Audio, Silent]);
    test.remove_audio(test.entries[0]);
    test.choose_file(1, true);
    test.tell();
    test.play(0);
    assert_eq!((&test.shown.state, test.player.sound.as_ref().unwrap().file.is_none()), (&State::Playing, true));
    test.press(Button::Pause);
    test.start_from(1, 0);
    assert_eq!(test.shown.state, State::Waiting(Waiting::File));
    test.choose_file(1, false);
    test.tell();
    test.settle();
    assert_eq!(test.shown.state, State::Playing);

    // Outside a book it waits too.
    let mut test = collection(&[Silent]);
    test.speaks();
    test.choose_file(0, true);
    test.tell();
    test.start(0);
    assert_eq!(test.shown.state, State::Waiting(Waiting::File));

    // There too, a text whose audio was removed is as one that never had any.
    let mut test = collection(&[Audio]);
    test.speaks();
    test.remove_audio(test.entries[0]);
    test.tell();
    test.start(0);
    test.settle();
    assert_eq!((&test.shown.state, test.player.sound.as_ref().unwrap().file.is_none()), (&State::Playing, true));
}

// Pausing, and what is noted.

#[test]
fn a_pause_notes_the_word_and_goes_on_there() {
    let mut test = spoken(&[Silent]);
    test.play(0);
    test.listen(3);
    let speech = test.speech();
    test.press(Button::Pause);
    assert_eq!((test.entry(0).place, test.book_place()), (Some(6), Some((0, 6))));
    assert_eq!((test.offset(), test.shown.seconds), (Some(6), 3.0));
    test.press(Button::Play);
    assert!(Arc::ptr_eq(&speech, &test.speech()) && test.player.makes.is_empty());
    test.listen(1);
    assert_eq!((test.shown.seconds, test.offset()), (4.0, Some(11)));
    // The app is gone without a pause.
    test.now += 15_000;
    test.listen(1);
    assert_eq!(test.entry(0).place, Some(11));
}

#[test]
fn a_pause_drops_the_group_that_is_not_whole() {
    let mut test = long(LONG);
    test.start(0);
    let make = test.make_groups(1);
    test.speech().buffer().add(make, &[0.0; 24_000]).unwrap();
    assert!(test.speech_begins());
    test.listen(6);
    test.press(Button::Pause);
    assert_eq!(test.entry(0).place, Some(15));
    assert!(test.machine.speeches().made_by(make).is_none());
    // The call returns after the pause, or after Play.
    let old = Event::Sound { number: make, report: Report::Made };
    assert!(test.send(old.clone()).is_empty());
    let commands = test.press(Button::Play);
    assert_eq!(commands.last().unwrap().action, Action::Make);
    assert!(test.send(old).is_empty());
    assert_eq!(test.speech().text_for(test.player.makes[0]).unwrap(), &LONG[15..]);
    test.settle();
    test.listen(1);
    assert_eq!(test.offset(), Some(15));
}

#[test]
fn a_place_from_elsewhere_moves_paused_speech() {
    let mut test = spoken(&[Silent]);
    test.play_from(0, 11);
    test.press(Button::Pause);
    test.arrive(0, 6, None, 60_000);
    test.tell();
    assert_eq!((test.reader(100).along.as_ref().unwrap().start, &test.shown.state), (6, &State::Paused));
    // The end stays the end until Play begins again.
    test.arrive(0, END, None, 120_000);
    test.tell();
    test.send(Event::WentToBackground);
    assert_eq!(test.entry(0).place, Some(END));
    test.press(Button::Play);
    test.settle();
    assert_eq!((test.shown.seconds, test.book_place()), (0.0, Some((0, 0))));

    // What plays goes on.
    test.arrive(0, 17, None, 180_000);
    test.tell();
    assert_eq!(test.shown.state, State::Playing);
    test.listen(3);
    test.press(Button::Pause);
    assert_eq!(test.entry(0).place, Some(6));
}

#[test]
fn a_library_that_fails_loses_no_heard_place() {
    let mut test = spoken(&[Silent]);
    test.play(0);
    test.listen(5);
    test.shelf.fails.set(true);
    test.now += 20_000;
    test.listen(1);
    assert!(matches!(test.shown.state, State::Failed(Failure::Library(_))));
    test.shelf.fails.set(false);
    test.send(Event::CameToFront);
    // It was heard up to there.
    assert_eq!(test.entry(0).place, Some(17));
    test.press(Button::Play);
    test.settle();
    assert_eq!((&test.shown.state, test.offset()), (&State::Playing, Some(17)));
}

// Moving.

#[test]
fn a_jump_uses_the_sound_that_is_there() {
    let mut test = long(LONG);
    test.start(0);
    test.make_groups(1);
    test.speech_begins();
    let speech = test.speech();
    test.press(Button::Pause);
    test.seek_text(5);
    assert!(Arc::ptr_eq(&speech, &test.speech()));
    assert_eq!((test.shown.seconds, test.entry(0).place), (2.0, Some(4)));
    test.settle();
    test.press(Button::Skip(-1.5));
    assert_eq!((test.shown.seconds, test.entry(0).place), (0.5, Some(0)));
    test.settle();

    // Beyond it nothing is made on a pause.
    test.press(Button::Skip(9.0));
    assert!(test.player.sound.is_none() && test.player.makes.is_empty());
    let place = test.entry(0).place.unwrap();
    assert!((15..30).contains(&place), "{place}");
    assert_eq!(test.shown.state, State::Paused);
    // Nor is it for one jump after the other.
    test.press(Button::Skip(-1.0));
    assert!(test.entry(0).place.unwrap() < place);
    test.seek_text(38);
    assert_eq!((test.entry(0).place, test.reader(100).along.as_ref().unwrap().start), (Some(38), 38));
    test.press(Button::Play);
    test.settle();
    assert_eq!((test.offset(), test.shown.seconds), (Some(36), 2.0));
    assert!(test.speech().text_for(0).is_none());
}

#[test]
fn a_jump_while_it_plays_speaks_from_there() {
    let mut test = long(LONG);
    test.start(0);
    test.make_groups(1);
    test.speech_begins();
    test.seek_text(40);
    test.seek_text(22);
    assert_eq!((&test.shown.state, test.offset()), (&State::Preparing, Some(20)));
    // To the word that is on its way.
    let loads = test.player.loads;
    test.seek_text(21);
    assert_eq!(test.player.loads, loads);
    // The calls for the first two are over before they begin.
    test.settle();
    assert_eq!((&test.shown.state, test.offset(), test.entry(0).place), (&State::Playing, Some(20), Some(20)));
    assert_eq!(test.player.loads, loads);
}

#[test]
fn a_tapped_word_is_spoken() {
    let mut test = spoken(&[Silent, Silent]);
    test.open(1, 0);
    test.in_reader(1, ReaderEvent::WordTapped(test.place(0, 6)));
    test.settle();
    assert_eq!((test.offset(), test.shown.seconds, test.entry(0).place), (Some(6), 2.0, Some(6)));
    test.in_reader(1, ReaderEvent::WordTapped(test.place(0, 17)));
    assert_eq!((test.shown.seconds, test.entry(0).place), (6.0, Some(17)));
    test.settle();
    test.press(Button::Pause);
    test.in_reader(1, ReaderEvent::WordTapped(test.place(0, 11)));
    test.settle();
    assert_eq!((&test.shown.state, test.offset()), (&State::Playing, Some(11)));
    test.in_reader(1, ReaderEvent::WordTapped(test.place(1, 6)));
    test.settle();
    assert_eq!((test.held(), test.offset(), test.book_place()), (Some(1), Some(6), Some((1, 6))));
}

#[test]
fn reading_on_moves_paused_speech() {
    let mut test = spoken(&[Silent, Silent]);
    test.play(0);
    test.press(Button::Pause);
    test.read(100, 0, 12);
    assert_eq!((test.shown.seconds, test.entry(0).place), (4.0, Some(12)));
    test.settle();
    test.read(100, 1, 7);
    assert_eq!((test.held(), test.player.sound.is_some()), (Some(1), false));
    assert_eq!(test.book_place(), Some((1, 7)));
    test.press_in(100, Button::Play);
    test.settle();
    assert_eq!((test.held(), test.offset()), (Some(1), Some(6)));
    // While it plays, reading changes nothing.
    test.read(100, 0, 0);
    assert_eq!((test.held(), test.book_place()), (Some(1), Some((1, 6))));
}

#[test]
fn the_end_is_the_end_of_the_text_and_play_begins_again() {
    let mut test = spoken(&[Silent]);
    test.play_from(0, 11);
    test.end();
    assert_eq!(test.shown.state, State::Finished);
    assert!(test.is_finished(0));
    assert_eq!(test.book_place(), Some((0, END)));
    test.press(Button::Play);
    test.settle();
    assert_eq!((&test.shown.state, test.shown.seconds), (&State::Playing, 0.0));
    test.end();
    test.relaunch();
    test.speaks();
    test.press(Button::Play);
    test.settle();
    assert_eq!((test.shown.seconds, test.offset()), (0.0, Some(0)));
}

/// The last time that was told is before it.
#[test]
fn the_end_is_noted_wherever_the_last_time_was() {
    let mut test = collection(&[Silent]);
    test.speaks();
    test.play(0);
    test.listen(3);
    test.end();
    assert_eq!((test.shown.share, test.entry(0).place), (1.0, Some(END - 1)));
    test.relaunch();
    test.speaks();
    test.press(Button::Play);
    test.settle();
    assert_eq!((test.shown.seconds, test.offset()), (0.0, Some(0)));
}

#[test]
fn a_skip_back_leaves_the_sentence_it_began_at() {
    for plays in [true, false] {
        let mut test = long(LONG);
        test.play_from(0, 38);
        if !plays {
            test.press(Button::Pause);
        }
        let places: Vec<_> = (0..4)
            .map(|_| {
                test.press(Button::Skip(-4.0));
                test.settle();
                test.entry(0).place.unwrap()
            })
            .collect();
        assert!(places.is_sorted_by(|a, b| a > b || (a, b) == (&0, &0)), "{places:?}");
        assert_eq!(places[3], 0);
    }
}

#[test]
fn a_skip_counts_in_the_text_the_library_has() {
    let mut test = long(LONG);
    test.play_from(0, 36);
    test.press(Button::Pause);
    test.relaunch();
    test.speaks();
    test.stores = false;
    let new = format!("{} {LONG}", "New words before all. ".repeat(20));
    test.edit(test.entries[0], &new);
    test.press(Button::Skip(-0.1));
    let place = test.entry(0).place.unwrap();
    assert!((465..=480).contains(&place), "{place}");
    test.stores = true;
    test.tell();
    test.press(Button::Play);
    test.settle();
    assert_eq!(test.speech().identity, test.entry(0).text);
}

#[test]
fn a_text_that_cannot_be_read_leaves_nothing_playing() {
    for chapters in [[Audio, Silent], [Silent, Silent]] {
        let mut test = spoken(&chapters);
        test.play(0);
        test.shelf.text_fails.set(true);
        test.press(Button::Next);
        assert!(matches!(test.shown.state, State::Failed(Failure::Library(_))));
        assert!(test.player.sound.is_none());
        test.shelf.text_fails.set(false);
        test.press(Button::Play);
        test.settle();
        assert_eq!((test.held(), &test.shown.state), (Some(1), &State::Playing));
    }
}

#[test]
fn a_text_that_was_heard_begins_again_from_a_reader_too() {
    // The last character can take two units.
    for text in [TEXT, "alpha beta gamma 😀"] {
        for opens in [true, false] {
            let mut test = if opens { collection(&[Silent, Audio]) } else { collection(&[Silent]) };
            test.edit(test.entries[0], text);
            test.set_plays_on(false);
            test.tell();
            test.speaks();
            test.play(0);
            test.end();
            if opens {
                test.play(1);
                test.press(Button::Pause);
                test.open(1, 0);
                test.press_in(1, Button::Play);
            } else {
                test.relaunch();
                test.speaks();
                test.press(Button::Play);
            }
            test.settle();
            assert_eq!((test.held(), test.shown.seconds, test.offset()), (Some(0), 0.0, Some(0)), "{text} {opens}");
        }
    }
}

#[test]
fn a_model_that_goes_takes_the_prepared_file_with_it() {
    let mut test = spoken(&[Silent, Audio]);
    test.play(0);
    test.listen(1);
    assert!(test.player.prepared.is_some());
    test.send(Event::EnginesChanged(vec![]));
    assert!(test.player.sound.is_none() && test.player.prepared.is_none());
    test.speaks();
    test.settle();
    test.listen(1);
    assert!(test.player.prepared.is_some(), "it is prepared again");
}

#[test]
fn a_model_that_goes_ends_its_speech_at_the_word() {
    for plays in [true, false] {
        let mut test = spoken(&[Silent, Silent]);
        test.play(0);
        test.listen(5);
        assert_eq!(test.player.makes.len(), 1, "the next chapter is prepared");
        if !plays {
            test.press(Button::Pause);
        }
        test.send(Event::EnginesChanged(vec![]));
        assert!(test.player.sound.is_none());
        assert_eq!((&test.shown.state, test.shown.is_wanted), (&State::Waiting(Waiting::Model), plays));
        assert_eq!((test.shown.can_skip, test.entry(0).place), (false, Some(11)));
        assert!(!test.make() || test.player.makes.is_empty());
        test.speaks();
        if !plays {
            assert!(test.player.makes.is_empty());
            test.press(Button::Play);
        }
        test.settle();
        assert_eq!((&test.shown.state, test.offset()), (&State::Playing, Some(11)));
    }
}

#[test]
fn what_failed_has_nothing_to_skip_in() {
    let mut test = spoken(&[Silent]);
    test.open(1, 0);
    test.press_in(1, Button::Play);
    let number = test.player.makes.remove(0);
    test.send(Event::Sound { number, report: Report::MakeFailed });
    assert_eq!(test.shown.state, State::Failed(Failure::Unplayable));
    assert_eq!((test.shown.can_skip, test.reader(1).can_skip), (false, false));
}

#[test]
fn an_end_counts_only_once_all_is_made() {
    let mut test = long(LONG);
    test.start(0);
    test.make_groups(1);
    test.speech_begins();
    test.listen(6);
    test.report(Report::Ended);
    assert!(!test.is_finished(0) && test.shown.is_wanted);
}

// From one chapter to the next.

#[test]
fn chapters_are_spoken_one_after_the_other() {
    let mut test = spoken(&[Silent, Picture, Silent, Picture]);
    test.arrive(2, 11, None, 60_000);
    test.tell();
    test.play_from(0, 0);
    test.listen(1);
    // It is all made, so the engine is free for the next one.
    assert_eq!(test.player.makes.len(), 1);
    test.settle();
    assert_eq!(test.book_place().unwrap().0, 0);
    test.end();
    assert_eq!((test.held(), test.player.makes.len()), (Some(2), 0));
    test.settle();
    assert_eq!((test.shown.seconds, &test.shown.state), (0.0, &State::Playing));
    assert!(!test.shown.can_go_next);
    test.end();
    assert_eq!((test.held(), &test.shown.state), (Some(2), &State::Finished));
    assert_eq!(test.book_place(), Some((2, END)));
}

#[test]
fn speech_and_files_follow_each_other() {
    let mut test = spoken(&[Audio, Auxiliary, Silent, Audio]);
    test.play(0);
    test.seek(Target::Seconds(71.0));
    test.settle();
    test.listen(1);
    assert_eq!(test.player.makes.len(), 1);
    let make = test.player.makes[0];
    // The user goes back, and nothing is prepared any more.
    test.seek(Target::Seconds(10.0));
    test.settle();
    test.listen(1);
    assert!(test.machine.speeches().made_by(make).is_none() && test.player.makes.is_empty());
    test.seek(Target::Seconds(71.0));
    test.settle();
    test.listen(1);
    test.settle();
    test.end();
    assert_eq!((test.held(), test.player.makes.len()), (Some(2), 0));
    test.settle();
    test.listen(1);
    assert!(test.player.prepared.is_some());
    test.end();
    assert_eq!((test.held(), test.player.sound.as_ref().unwrap().took.is_some()), (Some(3), true));
    assert!(test.is_finished(2));
}

#[test]
fn next_takes_what_was_prepared_and_begins_at_the_start() {
    for listens in [false, true] {
        let mut test = spoken(&[Silent, Silent]);
        test.arrive(1, 11, None, 1_000);
        test.tell();
        test.play_from(0, 0);
        if listens {
            test.listen(1);
            test.settle();
        }
        test.press(Button::Next);
        assert_eq!((test.held(), test.player.makes.len()), (Some(1), if listens { 0 } else { 1 }));
        test.settle();
        assert_eq!((test.shown.seconds, test.book_place()), (0.0, Some((1, 0))));
        test.press(Button::Previous);
        test.settle();
        assert_eq!((test.held(), test.shown.seconds), (Some(0), 0.0));
    }
}

#[test]
fn leaving_a_chapter_is_asked_about_by_its_text() {
    let mut test = spoken(&[Silent, Silent]);
    test.play(0);
    test.seek_text(6);
    test.settle();
    let speech = test.speech();
    test.press(Button::Next);
    assert!(test.shown.question.is_some());
    test.press(Button::Decline);
    assert!(Arc::ptr_eq(&speech, &test.speech()) && test.shown.is_wanted);
}

#[test]
fn what_is_prepared_goes_with_its_reason() {
    let prepared = || {
        let mut test = spoken(&[Silent, Silent, Silent]);
        test.play(0);
        test.listen(1);
        assert!(test.machine.speeches().made_by(test.player.makes[0]).is_some());
        test
    };
    let is_made = |test: &Test| test.machine.speeches().made_by(test.player.makes[0]).is_some();
    let mut test = prepared();
    test.press(Button::Pause);
    assert!(!is_made(&test));
    let mut test = prepared();
    test.set_plays_on(false);
    test.tell();
    assert!(!is_made(&test));
    let mut test = prepared();
    test.press(Button::Close);
    assert!(!is_made(&test));
    let mut test = prepared();
    test.start_from(2, 0);
    assert!(!is_made(&test));
    let mut test = prepared();
    test.library().set_speech(test.folder, voice("phonon:Alfie", 1.0)).unwrap();
    test.tell();
    assert!(!is_made(&test));
    // The place saved in the next chapter means nothing: it begins at its start.
    let mut test = prepared();
    test.arrive(1, 11, None, 60_000);
    test.tell();
    assert!(is_made(&test));
    test.install(test.entries[1], 1.0);
    test.tell();
    assert!(!is_made(&test));
    test.listen(1);
    assert!(test.player.prepared.is_some());
}

#[test]
fn a_failed_preparation_is_tried_again_at_the_chapter() {
    let mut test = spoken(&[Silent, Silent]);
    test.play(0);
    test.listen(1);
    let number = test.player.makes.remove(0);
    test.send(Event::Sound { number, report: Report::MakeFailed });
    test.listen(1);
    assert_eq!((&test.shown.state, test.player.makes.len()), (&State::Playing, 0));
    test.end();
    assert_eq!((test.held(), test.player.makes.len()), (Some(1), 1));
    test.settle();
    assert_eq!(test.shown.state, State::Playing);
}

#[test]
fn a_collection_speaks_what_is_asked_for_and_passes_over_the_rest() {
    let mut test = collection(&[Audio, Silent, Audio]);
    test.speaks();
    test.play(0);
    test.end();
    assert_eq!(test.held(), Some(2));
    test.press(Button::Pause);
    test.play(1);
    assert_eq!((test.held(), &test.shown.state), (Some(1), &State::Playing));
    test.end();
    assert_eq!(test.held(), Some(2));
}

// The engine.

#[test]
fn an_engine_that_fails_stops_the_sound_where_it_was() {
    // It says so, or it makes nothing.
    for report in [Report::MakeFailed, Report::Made] {
        let mut test = long(LONG);
        test.start(0);
        let number = test.make_groups(1);
        test.speech_begins();
        test.listen(3);
        let commands = test.send(Event::Sound { number, report: Report::Made });
        assert_eq!(commands.len(), 1);
        let number = test.player.makes.remove(0);
        test.send(Event::Sound { number, report });
        assert_eq!((&test.shown.state, test.entry(0).place), (&State::Failed(Failure::Unplayable), Some(4)));
        assert!(test.player.sound.is_none() && !test.shown.is_wanted);
        test.press(Button::Play);
        test.settle();
        assert_eq!((&test.shown.state, test.offset()), (&State::Playing, Some(4)));
    }
}

#[test]
fn a_group_without_an_end_fails() {
    let mut test = spoken(&[Silent]);
    test.start(0);
    let number = test.player.makes.remove(0);
    let speech = test.speech();
    let second = [0.0; SAMPLE_RATE];
    let failed = (0..130).any(|_| speech.buffer().add(number, &second).is_err());
    assert!(failed);
    test.send(Event::Sound { number, report: Report::MakeFailed });
    assert_eq!(test.shown.state, State::Failed(Failure::Unplayable));
}

/// A long sentence is heard before all of it is made.
#[test]
fn a_pause_inside_a_group_is_at_the_word_that_was_heard() {
    let mut test = long(LONG);
    test.start(0);
    let number = test.player.makes[0];
    let speech = test.speech();
    speech.buffer().add(number, &[0.0; 4 * SAMPLE_RATE]).unwrap();
    for (start_offset, end_offset, start) in [(0, 3, 0.0), (4, 7, 1.0), (8, 11, 2.0)] {
        let early = TimedWord { start_offset, end_offset, start, end: start + 1.0 };
        speech.buffer().early(number, early).unwrap();
    }
    test.speech_begins();
    test.listen(1);
    let word = |test: &Test| test.shown.word.as_ref().map(|word| (word.start, word.end));
    assert_eq!((test.offset(), word(&test)), (Some(4), Some((4, 7))));
    test.press(Button::Pause);
    assert_eq!((test.offset(), word(&test)), (Some(4), Some((4, 7))));
    assert_eq!(test.library().track(test.entries[0]).unwrap().unwrap().at.place.map(|(offset, _)| offset), Some(4));
}

#[test]
fn speech_that_runs_dry_is_prepared_again() {
    let mut test = long(LONG);
    test.start(0);
    let number = test.make_groups(1);
    test.speech_begins();
    test.listen(6);
    test.report(Report::RanDry);
    assert_eq!((&test.shown.state, test.shown.is_wanted), (&State::Preparing, true));
    test.speech().buffer().add(number, &[0.0; SAMPLE_RATE]).unwrap();
    assert_eq!(test.speech().buffer().take(None, 1), Taken::NotYet);
    test.send(Event::Sound { number, report: Report::Made });
    test.settle();
    test.listen(1);
    assert_eq!((&test.shown.state, test.offset()), (&State::Playing, Some(SENTENCES[1])));
}

#[test]
fn more_is_made_while_a_minute_is_left() {
    // A sentence of a minute each.
    let sentence = format!("{}end. ", "word ".repeat(29));
    let mut test = long(sentence.repeat(6).trim_end());
    test.start(0);
    test.settle();
    assert!(!test.speech().buffer().is_being_made());
    assert!(!test.speech().buffer().is_made());
    test.listen(59);
    assert!(test.player.makes.is_empty());
    test.listen(1);
    assert_eq!(test.player.makes.len(), 1);
    test.settle();
    // Faster it is over sooner.
    test.press(Button::SetRate(2.0));
    assert_eq!(test.player.makes.len(), 1);
}

// The library changes.

#[test]
fn a_file_that_comes_takes_over_at_the_word() {
    for plays in [true, false] {
        let mut test = spoken(&[Audio, Silent]);
        test.play(0);
        test.end();
        assert_eq!(test.held(), Some(1));
        test.settle();
        test.listen(5);
        if !plays {
            test.press(Button::Pause);
        }
        test.install(test.entries[1], 1.0);
        test.tell();
        assert!(test.player.sound.as_ref().unwrap().file.is_some());
        assert_eq!((test.shown.seconds, test.shown.is_wanted), (50.0, plays));
        assert!(test.machine.speeches().of(test.machine.number()).is_none());
    }
}

#[test]
fn a_file_that_goes_is_made_up_for_at_the_word() {
    let mut test = spoken(&[Audio]);
    test.play_at(0, 55.0, true);
    let AudioState::Here(file) = test.entry(0).audio else { panic!() };
    std::fs::remove_file(file).unwrap();
    test.send(Event::LibraryChanged(Changes::default()));
    test.settle();
    assert_eq!((&test.shown.state, test.offset(), test.shown.seconds), (&State::Playing, Some(11), 4.0));
}

/// The apps remove no audio that plays, but it can begin to play meanwhile.
#[test]
fn audio_that_is_removed_while_it_plays_leaves_the_place() {
    let mut test = spoken(&[Audio]);
    test.play_at(0, 55.0, true);
    test.remove_audio(test.entries[0]);
    test.tell();
    assert_eq!((&test.shown.state, test.entry(0).place), (&State::Paused, Some(11)));
    test.press(Button::Play);
    test.settle();
    assert_eq!((&test.shown.state, test.offset()), (&State::Playing, Some(11)));
}

#[test]
fn an_edit_goes_on_where_the_place_went() {
    for plays in [true, false] {
        let mut test = collection(&[Silent]);
        test.speaks();
        test.play_from(0, 11);
        if !plays {
            test.press(Button::Pause);
        }
        test.edit(test.entries[0], "🍏 **alpha** beta gamma delta");
        test.tell();
        assert_eq!((test.entry(0).place, test.shown.is_wanted), (Some(14), plays));
        if !plays {
            assert!(test.player.sound.is_none());
            test.press(Button::Play);
        }
        test.settle();
        assert_eq!((&test.shown.state, test.offset()), (&State::Playing, Some(14)));
        assert!(test.speech().text_for(0).is_none());
    }
}

#[test]
fn a_text_that_changed_before_the_player_is_told_is_not_spoken_by_its_old_places() {
    let mut test = collection(&[Silent]);
    test.speaks();
    test.open(1, 0);
    test.in_reader(1, ReaderEvent::PlaceChosen(test.place(0, 11)));
    test.play(0);
    test.press(Button::Pause);
    test.edit(test.entries[0], "New: alpha beta gamma delta");
    test.stores = false;
    test.seek_text(17);
    test.press(Button::Play);
    test.stores = true;
    test.tell();
    test.settle();
    assert_eq!((&test.shown.state, test.speech().identity.clone()), (&State::Playing, test.entry(0).text));
}

#[test]
fn an_edit_that_changes_no_text_changes_no_sound() {
    let mut test = collection(&[Silent]);
    test.speaks();
    test.play_from(0, 11);
    let speech = test.speech();
    test.library().set_finished(test.entries[0], true).unwrap();
    test.tell();
    assert!(Arc::ptr_eq(&speech, &test.speech()));
}

#[test]
fn an_interruption_goes_on_in_the_same_speech() {
    let mut test = spoken(&[Silent]);
    test.play(0);
    test.listen(3);
    let speech = test.speech();
    test.send(Event::InterruptionBegan);
    assert_eq!((&test.shown.state, test.entry(0).place), (&State::Paused, Some(6)));
    test.send(Event::InterruptionEnded { resumes: true });
    assert!(Arc::ptr_eq(&speech, &test.speech()) && test.shown.is_wanted);
    test.listen(1);
    assert_eq!(test.shown.state, State::Playing);
}

#[test]
fn every_reader_goes_along_and_a_free_one_starts_where_it_is() {
    let mut test = spoken(&[Silent, Silent]);
    test.open(1, 0);
    test.press_in(1, Button::Play);
    test.settle();
    test.listen(3);
    assert_eq!(test.reader(1).along.as_ref().unwrap().start, 6);
    assert_eq!((test.reader(1).has_audio, test.reader(1).can_skip), (false, true));
    test.open_chosen(2, 1);
    assert!(!test.reader(2).controls_sound);
    test.press_in(2, Button::Play);
    test.settle();
    assert_eq!((test.held(), test.reader(2).controls_sound), (Some(1), true));
}

#[test]
fn a_chosen_file_is_awaited_only_while_the_user_wants_it() {
    let mut test = spoken(&[Silent, Silent]);
    test.choose_file(1, true);
    test.tell();
    test.play(0);
    assert_eq!(test.machine.awaited_file(), None);
    test.start_from(1, 0);
    assert_eq!(test.machine.awaited_file(), Some(test.entries[1]));
    test.press(Button::Pause);
    assert_eq!(test.machine.awaited_file(), None);
}
