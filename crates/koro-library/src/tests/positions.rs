//! The place of the listener when audio, timings and texts change.

use koro_book::markdown_document;

use super::*;
use crate::position::{Listened, Place, Position, resume_time, time_of};
use crate::time::Time;

const EARLIER: Time = Time(1_000);
const LATER: Time = Time(2_000);

/// An entry with audio "A" of three words, a second each.
struct Device {
    library: Fixture,
    entry: Uuid,
}

fn device() -> Device {
    let library = library();
    let entry = library.new_entry(library.new_folder("Mine", None), "one two three");
    let device = Device { library, entry };
    device.install("A", timings(1.0));
    device
}

impl Device {
    fn install(&self, name: &str, words: Vec<TimedWord>) {
        self.try_install(name, words).unwrap();
    }

    fn try_install(&self, name: &str, words: Vec<TimedWord>) -> Result<()> {
        let text = self.library.entry(self.entry).unwrap().text;
        let audio = NewAudio { file: self.library.staged(name), origin: generated(), text, words };
        self.library.install_audio(self.entry, audio)
    }

    fn listen(&self, seconds: f64, duration: Option<f64>, at: Time) {
        self.library.listen(self.entry, seconds, duration).unwrap();
        self.library.change_record(self.entry, |entry: &mut EntryRecord| {
            entry.listened.as_mut().unwrap().at = at;
            // Without timings the earlier place stays.
            if let Some(place) = entry.place.as_mut().filter(|place| place.at > LATER) {
                place.at = at;
            }
        });
    }

    fn position(&self) -> Position {
        self.library.entry_record(self.entry).position()
    }

    fn offset(&self) -> Option<u32> {
        self.position().place.map(|place| place.offset)
    }

    fn seconds(&self) -> Option<f64> {
        self.position().listened.map(|listened| listened.seconds)
    }

    fn start(&self) -> Option<f64> {
        self.library.start_time(self.entry).unwrap()
    }
}

#[test]
fn new_audio_continues_at_the_same_word_and_keeps_the_date() {
    let device = device();
    device.listen(2.4, None, EARLIER);
    device.install("B", timings(2.0));
    let position = device.position();
    let place = position.place.unwrap();
    assert_eq!((place.offset, place.at), (8, EARLIER));
    assert_eq!(position.listened.unwrap(), Listened { seconds: 4.0, audio: sha("B"), at: EARLIER });
}

#[test]
fn a_collection_starts_at_the_first_word_and_a_book_at_the_start_of_the_audio() {
    let device = device();
    device.install("B", vec![word(0, 13, 0.8, 1.8)]);
    let text = device.library.entry(device.entry).unwrap().text;
    device.library.save_reading_place(device.entry, 0, &text).unwrap();
    assert_eq!(device.start(), Some(0.8));
    device.install("C", vec![word(0, 13, 0.6, 1.8)]);
    assert_eq!(device.seconds(), Some(0.6));

    let words = [word(0, 13, 0.8, 1.8)];
    assert_eq!(time_of(0, &words), Some(0.8));
    assert_eq!(resume_time(0, &words, true), Some(0.0));
    assert_eq!(resume_time(3, &words, true), Some(0.8));
    assert_eq!(resume_time(0, &[], true), None);
}

/// Within a millisecond, and with a clock that was set back: the last thing the user did holds.
#[test]
fn what_the_user_did_last_holds_whatever_the_clock_says() {
    let device = device();
    let text = device.library.entry(device.entry).unwrap().text;
    let future = Time(2_000);
    device.library.set_time(1_000);
    device.library.listen(device.entry, 1.5, None).unwrap();
    device.library.change_record(device.entry, |entry: &mut EntryRecord| {
        entry.listened.as_mut().unwrap().at = future;
        entry.place.as_mut().unwrap().at = future;
    });
    for _ in 0..20 {
        device.library.save_reading_place(device.entry, 8, &text).unwrap();
        assert_eq!(device.start(), Some(2.0));
        device.library.listen(device.entry, 0.5, None).unwrap();
        assert_eq!(device.start(), Some(0.5));
    }
}

/// Otherwise it would beat a place that was read to later on another device.
#[test]
fn the_same_place_again_keeps_its_date() {
    let device = device();
    let text = device.library.entry(device.entry).unwrap().text;
    let save = |offset| device.library.save_reading_place(device.entry, offset, &text).unwrap();
    let date = |at| {
        device.library.change_record(device.entry, |entry: &mut EntryRecord| entry.place.as_mut().unwrap().at = at)
    };
    save(8);
    date(EARLIER);
    save(8);
    assert_eq!(device.position().place.unwrap().at, EARLIER);
    // Also after listening, once the place is the newer one.
    device.listen(0.5, None, EARLIER);
    save(8);
    date(LATER);
    save(8);
    assert_eq!(device.position().place.unwrap().at, LATER);
    save(4);
    assert!(device.position().place.unwrap().at > LATER);
}

/// The timings end before the audio, so many seconds have the place of the last word.
#[test]
fn the_place_of_the_seconds_chosen_in_the_text_is_where_the_audio_starts() {
    let device = device();
    device.install("B", vec![word(0, 3, 0.0, 1.0), word(4, 7, 1.0, 2.0)]);
    device.listen(60.0, None, EARLIER);
    assert_eq!((device.offset(), device.start()), (Some(4), Some(60.0)));
    let text = device.library.entry(device.entry).unwrap().text;
    device.library.save_reading_place(device.entry, 4, &text).unwrap();
    assert_eq!(device.start(), Some(1.0));
}

/// The place in the chapter is the same, but that of the book was in another one.
#[test]
fn back_at_the_same_place_of_a_chapter_the_book_follows() {
    let library = library();
    let book = library.import(None).unwrap().folder;
    let chapters = library.entries(book).unwrap();
    let save = |chapter: usize| library.save_reading_place(chapters[chapter].id, 2, &chapters[chapter].text).unwrap();
    save(0);
    let first = library.entry_record(chapters[0].id);
    save(1);
    save(0);
    assert_eq!(library.entry_record(chapters[0].id), first);
    assert_eq!(library.folder(book).unwrap().reading_place.unwrap().entry, chapters[0].id);
}

/// A player that was not stopped in time still says where it is.
#[test]
fn seconds_of_replaced_audio_are_refused() {
    let device = device();
    device.listen(0.5, None, EARLIER);
    device.install("B", timings(2.0));
    let before = device.position();
    let late = device.library.save_listened(device.entry, &sha("A"), 2.5, None);
    assert!(matches!(late, Err(Error::OtherAudio)));
    assert_eq!(device.position(), before);
}

/// Engines split words differently; converting back and forth would creep.
#[test]
fn other_voices_without_listening_do_not_move_the_place() {
    let device = device();
    device.listen(2.4, None, EARLIER);
    device.install("B", vec![word(0, 7, 0.0, 1.0), word(8, 13, 3.0, 4.0)]);
    device.install("C", vec![word(0, 13, 0.0, 1.0)]);
    device.install("D", timings(1.0));
    assert_eq!((device.offset(), device.seconds()), (Some(8), Some(2.0)));
}

#[test]
fn seconds_are_used_only_with_their_audio() {
    let place = |at| Some(Place { offset: 8, text: TextIdentity { version: 1, hash: "t".into() }, at });
    let listened = |at| Some(Listened { seconds: 2.5, audio: "A".into(), at });
    let start = |position: &Position, audio| position.start(audio, false, &timings(1.0), 13);
    let equal = Position { place: place(EARLIER), listened: listened(EARLIER) };
    assert_eq!((start(&equal, "A"), start(&equal, "other")), (Some(2.5), Some(2.0)));
    let read_on = Position { place: place(LATER), listened: listened(EARLIER) };
    assert_eq!(start(&read_on, "A"), Some(2.0));
    let heard = Position { place: None, listened: listened(EARLIER) };
    assert_eq!((start(&heard, "A"), start(&heard, "other")), (Some(2.5), None));
}

#[test]
fn the_same_audio_with_other_timings_keeps_the_exact_seconds() {
    let device = device();
    device.listen(2.4, None, EARLIER);
    device.install("A", vec![word(0, 13, 0.0, 1.0)]);
    assert_eq!(device.seconds(), Some(2.4));
}

#[test]
fn audio_that_goes_with_an_edit_leaves_no_seconds() {
    let device = device();
    device.listen(1.5, None, EARLIER);
    device.library.edit_now(device.entry, None, Some("zero one two three"), false).unwrap();
    // The place stays at its word, where new audio starts.
    assert_eq!((device.seconds(), device.offset()), (None, Some(9)));
    device.install("B", vec![word(0, 8, 0.0, 3.0), word(9, 18, 3.0, 6.0)]);
    assert_eq!(device.seconds(), Some(3.0));
}

#[test]
fn audio_without_usable_timings_is_refused_and_nothing_moves() {
    let device = device();
    device.listen(2.4, None, EARLIER);
    let before = device.library.entry_record(device.entry);
    let files = device.library.file_names();
    for words in [vec![], vec![word(8, 14, 0.0, 1.0)], vec![word(0, 3, 2.0, 1.0)], vec![word(0, 3, f64::NAN, 1.0)]] {
        assert!(matches!(device.try_install("B", words), Err(Error::UnusableTimings)));
    }
    assert_eq!(device.library.entry_record(device.entry), before);
    assert_eq!(device.library.file_names(), files);
}

#[test]
fn the_end_of_the_audio_stays_the_end() {
    let device = device();
    device.listen(3.0, Some(3.0), EARLIER);
    assert_eq!(device.offset(), Some(13));
    device.install("B", timings(2.0));
    assert_eq!(device.start(), None);
}

#[test]
fn the_last_timed_word_is_not_the_end_of_the_text() {
    let device = device();
    device.install("A", timings(1.0)[..2].to_vec());
    // Past the timings, then at the end of the audio.
    device.listen(2.5, None, EARLIER);
    assert_eq!(device.offset(), Some(4));
    device.listen(3.0, Some(3.0), LATER);
    assert_eq!(device.offset(), Some(4));
    device.install("B", timings(2.0));
    assert_eq!(device.start(), Some(2.0));
}

#[test]
fn fuller_timings_of_the_same_audio_place_the_same_position_again() {
    let device = device();
    device.install("A", timings(1.0)[..2].to_vec());
    device.listen(2.5, None, EARLIER);
    device.install("A", timings(1.0));
    assert_eq!((device.offset(), device.seconds()), (Some(8), Some(2.5)));
}

#[test]
fn new_timings_that_still_stop_before_the_place_read_to_leave_it() {
    let text = markdown_document("one two three four").projection();
    let at = Some(Place { offset: 14, text: text.identity(), at: EARLIER });
    let listened = Some(Listened { seconds: 5.0, audio: "A".into(), at: EARLIER });
    let mut position = Position { place: at.clone(), listened };
    position.derive_place("A", true, &timings(1.0), &text);
    assert_eq!(position.place, at);
    // Timings that reach it know better.
    let whole = [timings(1.0), vec![word(14, 18, 4.0, 6.0)]].concat();
    position.place.as_mut().unwrap().offset = 16;
    position.derive_place("A", true, &whole, &text);
    assert_eq!(position.place.unwrap().offset, 14);
}

#[test]
fn offsets_count_utf16_and_marks_after_the_last_word_belong_to_the_end() {
    let heard = |markdown: &str, seconds: f64, words: &[TimedWord]| {
        let mut position = Position::default();
        position.listen(seconds, "A", None, words, &markdown_document(markdown).projection(), EARLIER);
        position.place.map(|place| place.offset)
    };
    let words = [word(0, 2, 0.0, 1.0), word(3, 6, 1.0, 2.0)];
    assert_eq!(heard("📖 **мир**", 1.5, &words), Some(3));
    assert_eq!(heard("📖 **мир**", 2.5, &words), Some(6));
    assert_eq!((time_of(2, &words), time_of(5, &words), time_of(9, &words)), (Some(1.0), Some(1.0), Some(1.0)));
    assert_eq!(heard("one two three…", 5.0, &timings(1.0)), Some(14));
    assert_eq!(heard("one two three four", 5.0, &timings(1.0)), Some(8));
    assert_eq!(heard("one two three", 1.0, &[]), None);
}

#[test]
fn listening_in_a_book_moves_its_reading_place() {
    let library = library();
    let book = library.import(None).unwrap().folder;
    let two = library.entries(book).unwrap()[1].clone();
    let words = vec![word(0, 3, 1.0, 2.0), word(4, 10, 2.0, 3.0)];
    let audio = NewAudio { file: library.staged("A"), origin: generated(), text: two.text, words };
    library.install_audio(two.id, audio).unwrap();
    library.listen(two.id, 2.5, None).unwrap();
    assert_eq!(library.folder(book).unwrap().reading_place, Some(ReadingPlace { entry: two.id, offset: 4 }));
    library.save_reading_place(two.id, 0, &library.entry(two.id).unwrap().text).unwrap();
    assert_eq!(library.start_time(two.id).unwrap(), Some(0.0));
}
