//! Where the user is in an entry: a place in its text, and the seconds of its audio. Playback, new audio, an edit and a
//! sync all choose and convert places here.
//!
//! The timings passed in are the current ones: a caller passes none for those of another text or audio.

use koro_book::{TextEdit, TextIdentity, TextProjection, TimedWord, Utf16Range};
use serde::{Deserialize, Serialize};

use crate::notes::floor_offset;
use crate::time::Time;

/// An offset in UTF-16 and the text it was made in. The length of the text is the end.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Place {
    pub offset: u32,
    pub text: TextIdentity,
    pub at: Time,
}

impl Place {
    /// The place after an edit of its text, with its date: at the start of the edit when that touched it. An empty text has
    /// none.
    pub fn moved(&self, edit: &TextEdit, new: &TextProjection) -> Option<Self> {
        let last = new.length().checked_sub(1)?;
        let moved = edit.map(Utf16Range::new(self.offset, 0)).map_or(edit.prefix, |range| range.location);
        Some(Self { offset: floor_offset(new.text(), moved.min(last)), text: new.identity(), at: self.at })
    }
}

/// Seconds, and the hash of the audio they were measured in.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Listened {
    pub seconds: f64,
    pub audio: String,
    pub at: Time,
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct Position {
    pub place: Option<Place>,
    pub listened: Option<Listened>,
}

impl Position {
    /// The seconds, when they were measured in the audio with this hash.
    pub fn seconds_in(&self, audio: &str) -> Option<f64> {
        self.listened.as_ref().filter(|listened| listened.audio == audio).map(|listened| listened.seconds)
    }

    /// The date for what the user does now: later than all they did here before, also within one millisecond or with a
    /// clock that was set back. The later one of the place and the seconds holds.
    pub fn next_date(&self, now: Time) -> Time {
        let place = self.place.as_ref().map(|place| place.at);
        Time::after(now, place.max(self.listened.as_ref().map(|listened| listened.at)))
    }

    /// The user chose the place in the text after they listened, or never listened.
    pub fn text_is_newer(&self) -> bool {
        self.place.as_ref().map(|place| place.at) > self.listened.as_ref().map(|listened| listened.at)
    }

    /// Where playback of the audio starts; none means its beginning.
    pub fn start(&self, audio: &str, is_book: bool, words: &[TimedWord], length: u32) -> Option<f64> {
        let seconds = self.seconds_in(audio);
        let Some(place) = &self.place else { return seconds };
        if seconds.is_some() && !self.text_is_newer() {
            return seconds;
        }
        // Nothing is left to hear, so it starts over.
        if place.offset >= length {
            return None;
        }
        resume_time(place.offset, words, is_book).or(seconds)
    }

    /// The user listened to `seconds` of the audio. Without timings the earlier place in the text stays.
    pub fn listen(
        &mut self,
        seconds: f64,
        audio: &str,
        duration: Option<f64>,
        words: &[TimedWord],
        text: &TextProjection,
        at: Time,
    ) {
        self.listened = Some(Listened { seconds, audio: audio.into(), at });
        if let Some(offset) = heard_place(seconds, duration, words, text.length(), || reach_end(words, text)) {
            self.place = Some(Place { offset, text: text.identity(), at });
        }
    }

    /// Brings the place in the text up to the seconds, while their audio and its timings are here. A place as recent as
    /// the seconds is kept: engines split words differently, so converting it again could move it.
    ///
    /// `timings_changed`: the same audio has new timings, which may place an equally recent position better, such as
    /// beyond where the earlier ones stopped.
    pub fn derive_place(&mut self, audio: &str, timings_changed: bool, words: &[TimedWord], text: &TextProjection) {
        let Some(Listened { seconds, at, .. }) = self.listened.clone().filter(|listened| listened.audio == audio)
        else {
            return;
        };
        if let Some(place) = &self.place {
            // The end was told by the length of the audio, which timings cannot improve on.
            let better = timings_changed && at == place.at && place.offset < text.length();
            if at <= place.at && !better {
                return;
            }
        }
        // Where the timings still stop before both, the user has read there and nobody knows better.
        let is_after = |word: &TimedWord| {
            word.end <= seconds
                && self.place.as_ref().is_some_and(|place| at == place.at && word.end_offset <= place.offset)
        };
        if words.iter().all(is_after) && !reach_end(words, text) {
            return;
        }
        if let Some(offset) = heard_place(seconds, None, words, text.length(), || reach_end(words, text)) {
            self.place = Some(Place { offset, text: text.identity(), at });
        }
    }

    /// Takes what is later in the position of another device. Its place has to be in the text the entry has, and seconds
    /// are taken only of the audio it has, `audio`: until other audio comes, those of the audio here stay.
    ///
    /// Of one moment the one further on, so that every device takes the same.
    pub fn merge(&mut self, other: &Self, audio: Option<&str>) {
        let rank = |place: &Place| (place.at, place.offset);
        if other.place.as_ref().map(rank) > self.place.as_ref().map(rank) {
            self.place.clone_from(&other.place);
        }
        let Some(theirs) = other.listened.as_ref().filter(|theirs| Some(theirs.audio.as_str()) == audio) else {
            return;
        };
        // Those of audio that was replaced here say nothing, however late: the place has what they said.
        let mine = self.listened.as_ref().filter(|mine| mine.audio == theirs.audio);
        if mine.is_none_or(|mine| (theirs.at, theirs.seconds) > (mine.at, mine.seconds)) {
            self.listened = Some(theirs.clone());
        }
    }

    /// Settles the seconds for the audio that was just installed. They keep the date of what the user did: other audio is
    /// no progress through the text.
    pub fn settle(&mut self, audio: &str, is_book: bool, words: &[TimedWord], length: u32) {
        let belongs = self.seconds_in(audio).is_some();
        if belongs && !self.text_is_newer() {
            return;
        }
        // At the end there are no seconds to give: playback starts over.
        let place = self.place.as_ref().filter(|place| place.offset < length);
        let resumed = place.and_then(|place| Some((resume_time(place.offset, words, is_book)?, place.at)));
        if let Some((seconds, at)) = resumed {
            self.listened = Some(Listened { seconds, audio: audio.into(), at });
        } else if !belongs {
            self.listened = None;
        }
    }
}

/// The place in the text once `seconds` of the audio were heard. As close to its end as playback from the start allows it is
/// the end of the text. Where the timings stop short of the text (`reach_end`), the end of the audio says nothing about the
/// rest of it.
pub fn heard_place(
    seconds: f64,
    duration: Option<f64>,
    words: &[TimedWord],
    length: u32,
    reach_end: impl Fn() -> bool,
) -> Option<u32> {
    let end = words.iter().map(|word| word.end).reduce(f64::max)?;
    let ended = seconds >= end || duration.is_some_and(|duration| seconds >= duration - 0.5);
    if ended && reach_end() {
        return Some(length);
    }
    // The word spoken then, or the last one before it.
    Some(words.iter().rfind(|word| word.start <= seconds).map_or(0, |word| word.start_offset))
}

/// Whether no word of the text is left after the last timed one.
pub fn reach_end(words: &[TimedWord], text: &TextProjection) -> bool {
    let covered = words.iter().map(|word| word.end_offset).max().unwrap_or(0);
    let mut offset = 0;
    text.text().chars().all(|character| {
        offset += character.len_utf16() as u32;
        offset <= covered || !character.is_alphanumeric()
    })
}

/// Where audio resumes for a saved place: the time of its word, except that the start of a chapter of a book is the start
/// of the audio, whether or not a pause comes before the first word.
pub fn resume_time(offset: u32, words: &[TimedWord], is_book: bool) -> Option<f64> {
    if is_book && offset == 0 && !words.is_empty() { Some(0.0) } else { time_of(offset, words) }
}

/// When the word at `offset` is spoken: the one containing it, else the nearest after it, else the last one.
pub fn time_of(offset: u32, words: &[TimedWord]) -> Option<f64> {
    let following = || words.iter().filter(|word| word.start_offset > offset).min_by_key(|word| word.start_offset);
    words
        .iter()
        .find(|word| (word.start_offset..word.end_offset).contains(&offset))
        .or_else(following)
        .or_else(|| words.iter().max_by_key(|word| word.start_offset))
        .map(|word| word.start)
}
