//! The sound of speech, and where in a text it begins.

use koro_book::TimedWord;

use crate::sentences::{sentence_start, word_at};
use crate::speech::{SAMPLE_RATE, SpeechBuffer, Stop, Taken};

const LENGTH: u32 = 1_000;

/// Spoken from the start of its text, by command 1.
fn spoken() -> SpeechBuffer {
    waiting_for(None)
}

fn waiting_for(word: Option<u32>) -> SpeechBuffer {
    let mut buffer = SpeechBuffer::new(LENGTH, 0, word, 1.0);
    buffer.begin(1);
    buffer
}

fn seconds(count: usize) -> Vec<f32> {
    vec![0.0; count * SAMPLE_RATE]
}

fn word_start(text: &str, offset: u32) -> u32 {
    word_at(text, offset).0
}

fn at(frame: usize) -> f64 {
    frame as f64 / SAMPLE_RATE as f64
}

fn word(start_offset: u32, end_offset: u32, start: f64, end: f64) -> TimedWord {
    TimedWord { start_offset, end_offset, start, end }
}

fn sound(start: usize, samples: &[f32]) -> Taken {
    Taken::Sound { start, samples: samples.into() }
}

/// How many samples there are from the first one kept.
fn kept(buffer: &mut SpeechBuffer, from: usize) -> usize {
    match buffer.take(Some(from), usize::MAX) {
        Taken::Sound { samples, .. } => samples.len(),
        _ => 0,
    }
}

#[test]
fn a_pause_drops_only_what_is_no_whole_group_and_late_sound() {
    let mut buffer = spoken();
    buffer.add(1, &[1.0, 2.0]).unwrap();
    buffer.complete(1, 9, vec![]).unwrap();
    buffer.add(1, &[3.0, 4.0]).unwrap();
    assert!(buffer.move_to(at(3)));
    buffer.stop();
    assert_eq!(buffer.take(Some(0), 10), sound(0, &[1.0, 2.0]));
    assert_eq!(buffer.position(), at(3));

    buffer.begin(2);
    assert_eq!((buffer.speaks_from(1), buffer.speaks_from(2)), (None, Some(9)));
    assert_eq!(buffer.add(1, &[99.0]), Err(Stop::Ended));
    assert_eq!(buffer.complete(1, 30, vec![]), Err(Stop::Ended));
    buffer.finish(1);
    // What was heard of the group is not heard again.
    buffer.add(2, &[3.0]).unwrap();
    assert_eq!(buffer.take(None, 10), Taken::NotYet);
    buffer.add(2, &[4.0]).unwrap();
    assert_eq!(buffer.take(None, 10), sound(3, &[4.0]));
}

#[test]
fn a_word_is_known_before_its_group_is_whole() {
    let mut buffer = spoken();
    buffer.add(1, &seconds(1)).unwrap();
    buffer.complete(1, 10, vec![word(0, 9, 0.0, 1.0)]).unwrap();
    buffer.begin(2);
    buffer.add(2, &seconds(3)).unwrap();
    buffer.early(2, word(0, 4, 0.0, 1.0)).unwrap();
    buffer.early(2, word(5, 9, 1.1, 2.0)).unwrap();
    assert_eq!(buffer.word_at(2.5), Some(word(15, 19, 2.1, 3.0)));
    assert_eq!((buffer.offset_at(1.5), buffer.offset_at(2.5)), (10, 15));
    // It is where the user is, and no place to go to: its time is not the last one.
    assert_eq!(buffer.start_of(15), None);
    // The last times take the place of all early ones.
    buffer.complete(2, 20, vec![word(0, 4, 0.0, 1.2)]).unwrap();
    assert_eq!((buffer.word_at(2.1), buffer.word_at(2.5)), (Some(word(10, 14, 1.0, 2.2)), None));
    assert_eq!(buffer.early(1, word(0, 4, 0.0, 1.0)), Err(Stop::Ended));
}

#[test]
fn early_words_that_were_heard_outlive_a_pause() {
    let mut buffer = spoken();
    buffer.add(1, &seconds(4)).unwrap();
    for (n, start) in [(0, 0.0), (1, 1.0), (2, 2.0), (3, 3.0)] {
        buffer.early(1, word(n * 10, n * 10 + 9, start, start + 1.0)).unwrap();
    }
    assert!(buffer.move_to(2.5));
    buffer.stop();
    assert_eq!((buffer.offset_at(2.5), buffer.word_at(3.5)), (20, None));
    // Made again, each takes the place of the one it was, and the others stay until then.
    buffer.begin(2);
    buffer.add(2, &seconds(2)).unwrap();
    buffer.early(2, word(0, 9, 0.0, 1.1)).unwrap();
    buffer.early(2, word(10, 19, 1.1, 1.9)).unwrap();
    assert_eq!(buffer.word_at(1.05).map(|word| word.start_offset), Some(0));
    assert_eq!(buffer.offset_at(2.5), 20);
    buffer.early(2, word(20, 29, 2.6, 3.0)).unwrap();
    assert_eq!(buffer.offset_at(2.5), 10);
}

/// Made again it can be slower, or faster.
#[test]
fn an_early_word_ends_those_before_a_pause_that_its_time_contradicts() {
    let paused = || {
        let mut buffer = spoken();
        buffer.add(1, &seconds(4)).unwrap();
        for n in 0..4 {
            buffer.early(1, word(n * 10, n * 10 + 9, f64::from(n), f64::from(n + 1))).unwrap();
        }
        assert!(buffer.move_to(3.5));
        buffer.begin(2);
        buffer.add(2, &seconds(3)).unwrap();
        buffer
    };
    let mut buffer = paused();
    buffer.early(2, word(10, 19, 1.0, 2.8)).unwrap();
    assert_eq!((buffer.offset_at(2.5), buffer.word_at(2.5).map(|word| word.start_offset)), (10, Some(10)));
    // Nothing is said against the next one yet.
    assert_eq!(buffer.offset_at(3.5), 30);

    let mut buffer = paused();
    buffer.early(2, word(20, 29, 0.8, 1.5)).unwrap();
    assert_eq!([0.5, 1.2, 1.7].map(|at| buffer.offset_at(at)), [0, 20, 20]);
}

#[test]
fn an_early_word_outside_the_text_that_is_made_counts_for_nothing() {
    let mut buffer = spoken();
    buffer.add(1, &seconds(1)).unwrap();
    buffer.early(1, word(LENGTH - 1, LENGTH + 1, 0.0, 1.0)).unwrap();
    assert_eq!(buffer.word_at(0.5), None);
}

#[test]
fn it_begins_at_the_word_once_its_group_is_whole() {
    let mut buffer = waiting_for(Some(4));
    buffer.add(1, &[1.0, 2.0, 3.0, 4.0]).unwrap();
    assert_eq!(buffer.take(None, 4), Taken::NotYet);
    assert_eq!(buffer.take(Some(0), 4), Taken::NotYet);
    assert!(!buffer.move_to(0.0));
    buffer.complete(1, 7, vec![word(4, 7, at(2), at(4))]).unwrap();
    assert_eq!(buffer.take(None, 4), sound(2, &[3.0, 4.0]));
    assert!(buffer.move_to(0.0));
    assert_eq!(buffer.take(None, 4), sound(0, &[1.0, 2.0, 3.0, 4.0]));
}

#[test]
fn a_word_without_a_time_begins_with_its_group() {
    let mut buffer = waiting_for(Some(12));
    buffer.add(1, &[1.0, 2.0]).unwrap();
    buffer.complete(1, 10, vec![word(0, 5, 0.0, at(1))]).unwrap();
    buffer.add(1, &[3.0, 4.0]).unwrap();
    buffer.complete(1, 20, vec![]).unwrap();
    assert_eq!(buffer.take(None, 4), sound(2, &[3.0, 4.0]));
}

/// The times of the engine can end in one point, as those told beyond the end of the sound do.
#[test]
fn a_word_whose_time_is_empty_begins_with_the_one_before_it() {
    let words = |last: f64| vec![word(0, 5, 0.0, 0.5), word(6, 9, 0.5, last), word(10, 14, last, last)];
    let mut buffer = waiting_for(Some(10));
    buffer.add(1, &seconds(1)).unwrap();
    buffer.complete(1, LENGTH, words(1.0)).unwrap();
    assert_eq!(buffer.position(), 0.5);
    assert_eq!(kept(&mut buffer, SAMPLE_RATE / 2), SAMPLE_RATE / 2);
    assert_eq!(buffer.start_of(10), Some(0.5));

    // None before it has a time: with its group.
    let mut buffer = waiting_for(Some(2));
    buffer.add(1, &seconds(1)).unwrap();
    buffer.complete(1, LENGTH, vec![word(0, 5, 1.0, 1.0)]).unwrap();
    assert_eq!(buffer.position(), 0.0);
    assert_eq!(buffer.start_of(2), Some(0.0));
}

#[test]
fn a_word_is_reached_at_one_time_before_and_after_it_is_there() {
    // In the second group: before its first time, of an empty one, and where the engine told of no word.
    for offset in [10, 16, 18] {
        let mut buffer = waiting_for(Some(offset));
        buffer.add(1, &seconds(2)).unwrap();
        buffer.complete(1, 10, vec![word(0, 9, 0.0, 2.0)]).unwrap();
        buffer.add(1, &seconds(2)).unwrap();
        buffer.complete(1, 20, vec![word(10, 12, 2.0, 2.0), word(13, 15, 2.5, 3.0), word(16, 17, 3.0, 3.0)]).unwrap();
        assert_eq!(buffer.position(), if offset == 10 { 2.0 } else { 2.5 });
        assert_eq!(buffer.start_of(offset), Some(buffer.position()));
        assert_eq!(buffer.start_of(20), None);
    }
}

/// 0.1 and 0.2 are more than 0.3.
#[test]
fn a_word_of_a_later_call_is_spoken_at_the_frame_it_starts_at() {
    let mut buffer = waiting_for(Some(10));
    buffer.add(1, &[0.0; SAMPLE_RATE / 10]).unwrap();
    buffer.complete(1, 10, vec![word(0, 9, 0.0, 0.1)]).unwrap();
    buffer.begin(2);
    buffer.add(2, &seconds(1)).unwrap();
    buffer.complete(2, 10, vec![word(0, 4, 0.2, 0.6), word(5, 9, 0.6, 1.0)]).unwrap();
    assert_eq!(buffer.position(), 0.3);
    assert_eq!(buffer.word_at(0.3).map(|word| word.start_offset), Some(10));
    assert_eq!(buffer.start_of(15), Some(0.7));
    assert_eq!(buffer.word_at(0.7).map(|word| word.start_offset), Some(15));
}

#[test]
fn a_word_is_no_place_to_go_to_once_its_start_is_gone() {
    let mut buffer = spoken();
    (0..40).for_each(|_| buffer.add(1, &seconds(1)).unwrap());
    buffer.complete(1, 20, vec![word(0, 5, 1.8, 2.2), word(6, 9, 2.2, 3.0)]).unwrap();
    assert_eq!(buffer.start_of(1), Some(1.8));
    assert!(buffer.move_to(32.0));
    // It is still heard in part, and shown.
    assert!(buffer.word_at(2.1).is_some());
    assert_eq!((buffer.start_of(0), buffer.start_of(1)), (None, None));
    assert_eq!(buffer.start_of(6), Some(2.2));
    assert_eq!(buffer.start_of(20), None);
}

#[test]
fn several_calls_are_on_one_line_of_time() {
    let mut buffer = waiting_for(Some(6));
    buffer.add(1, &seconds(1)).unwrap();
    buffer.complete(1, 10, vec![word(5, 9, 0.5, 1.0)]).unwrap();
    assert_eq!(buffer.position(), 0.5);
    buffer.begin(2);
    buffer.add(2, &seconds(1)).unwrap();
    buffer.complete(2, 3, vec![word(0, 3, 0.0, 0.5)]).unwrap();
    assert_eq!(buffer.word_at(1.0), Some(word(10, 13, 1.0, 1.5)));
    assert_eq!(buffer.word_at(1.5), None);
    assert_eq!((buffer.start_of(6), buffer.start_of(10)), (Some(0.5), Some(1.0)));
    assert_eq!(buffer.speaks_from(2), Some(10));
}

#[test]
fn what_is_before_a_distant_word_is_no_sound_ahead() {
    let mut buffer = waiting_for(Some(2));
    for end in 1..=2 {
        (0..60).for_each(|_| buffer.add(1, &seconds(1)).unwrap());
        assert_eq!(buffer.complete(1, end, vec![]), Ok(()));
    }
    assert_eq!(buffer.take(None, 1), Taken::NotYet);
    buffer.finish(1);
    assert!(buffer.needs_more());
    buffer.begin(2);
    buffer.add(2, &[1.0, 2.0]).unwrap();
    buffer.complete(2, 1, vec![word(0, 1, at(1), at(2))]).unwrap();
    assert_eq!(buffer.take(None, 1), sound(120 * SAMPLE_RATE + 1, &[2.0]));
    assert_eq!(kept(&mut buffer, 90 * SAMPLE_RATE), 30 * SAMPLE_RATE + 2);
    assert_eq!(buffer.take(Some(89 * SAMPLE_RATE), 1), Taken::NotYet);
}

#[test]
fn a_chunk_that_is_kept_in_part_keeps_its_words() {
    let mut buffer = spoken();
    (0..17).for_each(|_| buffer.add(1, &seconds(2)).unwrap());
    buffer.complete(1, 3, vec![word(0, 3, 2.0, 2.5)]).unwrap();
    assert!(buffer.move_to(33.0));
    assert!(buffer.move_to(2.0));
    assert!(buffer.word_at(2.0).is_some());
    assert!(buffer.move_to(34.0));
    assert_eq!(buffer.word_at(2.0), None);
}

#[test]
fn two_minutes_are_made_ahead_and_half_a_minute_stays() {
    let mut buffer = spoken();
    for end in 1..=120 {
        buffer.add(1, &seconds(1)).unwrap();
        let expected = if end == 120 { Err(Stop::Enough) } else { Ok(()) };
        assert_eq!(buffer.complete(1, end, vec![]), expected);
    }
    assert!(buffer.is_being_made());
    buffer.finish(1);
    assert!(!buffer.is_being_made() && !buffer.needs_more());
    assert!(buffer.move_to(50.0));
    assert!(!buffer.move_to(19.0));
    assert!(buffer.move_to(20.0) && buffer.move_to(50.0));
    assert!(!buffer.needs_more());
    // It is over sooner when it is heard faster.
    buffer.set_rate(2.0);
    assert!(buffer.needs_more());
    buffer.set_rate(1.0);
    assert!(buffer.move_to(60.0));
    assert!(buffer.needs_more());
    buffer.begin(2);
    assert!(!buffer.needs_more());
}

#[test]
fn enough_is_counted_as_it_is_heard() {
    let mut buffer = spoken();
    buffer.set_rate(2.0);
    for end in 1..=4 {
        (0..60).for_each(|_| buffer.add(1, &seconds(1)).unwrap());
        assert_eq!(buffer.complete(1, end, vec![]), if end == 4 { Err(Stop::Enough) } else { Ok(()) });
    }
}

#[test]
fn a_group_without_an_end_is_an_error() {
    let mut buffer = spoken();
    (0..120).for_each(|_| buffer.add(1, &seconds(1)).unwrap());
    assert_eq!(buffer.add(1, &[0.0]), Err(Stop::Broken));
    assert_eq!(buffer.complete(1, 50, vec![]), Err(Stop::Broken));
    assert_eq!(kept(&mut buffer, 0), 0);
    assert_eq!((buffer.finish(1), buffer.finish(1)), (Some(false), None));
    // The next one begins where that one did.
    buffer.begin(2);
    assert_eq!(buffer.speaks_from(2), Some(0));
}

#[test]
fn a_group_ends_further_on_and_inside_the_text() {
    for end in [0, LENGTH + 1] {
        let mut buffer = spoken();
        buffer.add(1, &[1.0]).unwrap();
        assert_eq!(buffer.complete(1, end, vec![]), Err(Stop::Broken));
    }
}

#[test]
fn the_end_comes_after_all_sound() {
    let mut buffer = spoken();
    buffer.add(1, &seconds(2)).unwrap();
    assert_eq!(buffer.left(), None);
    assert_eq!(buffer.take(Some(2 * SAMPLE_RATE), 1), Taken::NotYet);
    buffer.complete(1, LENGTH, vec![]).unwrap();
    buffer.finish(1);
    buffer.set_rate(2.0);
    assert_eq!(buffer.left(), Some(1.0));
    assert!(buffer.is_made() && !buffer.needs_more());
    assert_eq!(kept(&mut buffer, 0), 2 * SAMPLE_RATE);
    assert_eq!(buffer.take(Some(2 * SAMPLE_RATE), 1), Taken::End);
}

#[test]
fn sound_that_ran_dry_goes_on_with_some_in_hand() {
    let mut buffer = spoken();
    buffer.add(1, &seconds(1)).unwrap();
    // At the start it does not wait.
    assert_eq!(kept(&mut buffer, 0), SAMPLE_RATE);
    assert!(buffer.move_to(1.0));
    buffer.run_dry();
    buffer.add(1, &seconds(2)).unwrap();
    assert_eq!(buffer.take(None, 1), Taken::NotYet);
    buffer.add(1, &seconds(1)).unwrap();
    assert_eq!(kept(&mut buffer, SAMPLE_RATE), 3 * SAMPLE_RATE);
    // After that the last sample is given too.
    assert_eq!(kept(&mut buffer, 4 * SAMPLE_RATE - 1), 1);
    // Before the end there is nothing to wait for.
    assert!(buffer.move_to(4.0));
    buffer.run_dry();
    buffer.add(1, &[1.0]).unwrap();
    assert_eq!(buffer.take(None, 9), Taken::NotYet);
    buffer.complete(1, LENGTH, vec![]).unwrap();
    assert_eq!(buffer.take(None, 9), sound(4 * SAMPLE_RATE, &[1.0]));
}

#[test]
fn sound_is_taken_across_blocks() {
    let mut buffer = spoken();
    buffer.add(1, &[1.0, 2.0]).unwrap();
    buffer.add(1, &[]).unwrap();
    buffer.add(1, &[3.0, 4.0, 5.0]).unwrap();
    assert_eq!(buffer.take(Some(1), 3), sound(1, &[2.0, 3.0, 4.0]));
    assert_eq!(buffer.take(Some(4), 3), sound(4, &[5.0]));
}

#[test]
fn a_place_beyond_the_sound_is_estimated() {
    let mut buffer = SpeechBuffer::new(LENGTH, 100, None, 1.0);
    assert_eq!(buffer.estimate(100, 10.0, 1.0), 250);
    assert_eq!(buffer.estimate(100, 10.0, 1.2), 280);
    assert_eq!(buffer.estimate(100, -10.0, 1.0), 0);
    assert_eq!(buffer.estimate(100, 1e9, 1.0), LENGTH);
    buffer.begin(1);
    buffer.add(1, &seconds(4)).unwrap();
    // 20 units in 2 s.
    buffer.complete(1, 40, vec![word(0, 8, 1.0, 2.0), word(10, 20, 2.0, 3.0)]).unwrap();
    assert!(buffer.move_to(2.0));
    assert_eq!(buffer.estimate(110, 5.0, 1.0), 160);
    assert_eq!(buffer.estimate(110, -3.0, 1.0), 80);
}

#[test]
fn a_skip_before_the_chosen_word_is_there_counts_from_that_word() {
    let mut buffer = waiting_for(Some(500));
    buffer.add(1, &seconds(10)).unwrap();
    // 10 units a second.
    buffer.complete(1, 100, vec![word(0, 50, 0.0, 5.0), word(50, 100, 5.0, 10.0)]).unwrap();
    assert_eq!(buffer.estimate(500, 15.0, 1.0), 650);
    assert_eq!(buffer.estimate(500, -15.0, 1.0), 350);
}

#[test]
fn a_word_is_spoken_at_the_very_frame_it_starts_at() {
    for frames in [1, 7, 12_345, 23_999] {
        let start = at(frames) - 0.4 / SAMPLE_RATE as f64;
        let mut buffer = waiting_for(Some(1));
        buffer.add(1, &seconds(2)).unwrap();
        buffer.complete(1, 9, vec![word(1, 4, start, 1.5)]).unwrap();
        assert!(buffer.word_at(buffer.position()).is_some());
        assert!(buffer.move_to(start));
        assert!(buffer.word_at(buffer.position()).is_some());
    }
}

/// The offset of the last `word` in `text`.
fn last(text: &str, word: &str) -> u32 {
    text[..text.rfind(word).unwrap()].encode_utf16().count() as u32
}

#[test]
fn a_jump_begins_with_its_sentence() {
    let sentence = |text: &str, word: &str| {
        let start = sentence_start(text, last(text, word));
        String::from_utf16(&text.encode_utf16().skip(start as usize).collect::<Vec<_>>()).unwrap()
    };
    let text = "A café. The boat passed the boat.";
    assert_eq!(sentence(text, "boat"), "The boat passed the boat.");
    assert_eq!(sentence(text, "café"), text);
    assert_eq!(sentence("🛶 One.\n“Two three.” Four", "three"), "“Two three.” Four");
    assert_eq!(sentence("One two\nthree four", "four"), "three four");
    for text in [
        "He met Mr. Smith there.",
        "By J. R. R. Tolkien himself.",
        "In the U.S. Army he slept.",
        "It cost 3.14 or so.",
        "Tea, milk etc. and bread.",
        "(Dr. Jones left.)",
    ] {
        let end = text.trim_end_matches(['.', ')']).rsplit(' ').next().unwrap();
        assert_eq!(sentence(text, end), text);
    }
    assert_eq!(sentence("It was I. He knew.", "knew"), "He knew.");
    assert_eq!(sentence_start(text, 33), 33);
    assert_eq!(sentence_start("", 0), 0);
}

#[test]
fn a_place_between_words_is_the_next_word() {
    let text = "Один two,\n\n— three! 🛶";
    let start = |offset| word_start(text, offset);
    assert_eq!([0, 2, 4, 5, 7, 8, 9, 11, 12, 13, 15].map(start), [0, 0, 5, 5, 5, 13, 13, 13, 13, 13, 13]);
    // After the last one it is the last one.
    assert_eq!([18, 20, 21, 99].map(start), [13; 4]);
    assert_eq!(word_start("…", 1), 0);
    // An underscore is a part of the word for Unicode, and a mark around it for the engine's words.
    assert_eq!([5, 6, 8, 10].map(|offset| word_start("Read _this_ now", offset)), [6; 4]);
    assert_eq!(word_start("Read __ now", 5), 8);
}
