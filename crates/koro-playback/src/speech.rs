//! The sound of one text that is being spoken. It has no thread and no engine: one side adds what the engine gives, the other
//! takes it, and the machine says where the user is.

use std::collections::VecDeque;

use koro_book::TimedWord;

/// Samples in a second.
pub const SAMPLE_RATE: usize = 24_000;

/// So much sound is made ahead, in seconds of listening.
const ENOUGH: f64 = 120.0;
/// With so much left more is made.
const REFILL: f64 = 60.0;
/// So much stays for going back, in seconds of sound.
const BACK: usize = 30;
/// More sound without the end of a group is an error of the engine, in seconds of sound. It would fill the memory.
const LONGEST_GROUP: usize = 120;
/// Sound that ran out goes on once so much is there, in seconds of listening. Else it would stutter.
const AFTER_DRY: f64 = 3.0;
/// UTF-16 units spoken in a second at speed 1, until there are words to measure it by.
const UNITS_PER_SECOND: f64 = 15.0;

/// The engine makes sound faster than it is heard, in calls that end and begin again. All that they give is on one line of
/// time, from the start of the first call.
///
/// Sound counts for good once its group is whole: only then its words are known, and where in the text to go on. Of a call
/// that is stopped the rest is dropped and made again.
pub struct SpeechBuffer {
    /// Of the text, in UTF-16 units.
    length: u32,
    /// Where the next call goes on in the text.
    next: u32,
    chunks: VecDeque<Chunk>,
    /// Their times are those of whole frames, as all times here, so that a word is found at the frame it starts at.
    words: Vec<TimedWord>,
    groups: Vec<Group>,
    /// The frame after the last one.
    end: usize,
    /// The end of the last whole group.
    whole: usize,
    /// Where the user is. It can be beyond the end, when what was heard is made again.
    position: usize,
    /// The word to start at, until its group is there.
    awaited: Option<u32>,
    call: Option<Call>,
    rate: f64,
    ran_dry: bool,
}

struct Chunk {
    start: usize,
    samples: Vec<f32>,
}

/// A whole group: where it begins in the text and in the sound.
struct Group {
    offset: u32,
    start: usize,
}

/// One call of the engine, by the number of its command.
struct Call {
    number: u64,
    /// What it counts from: its first frame, and its place in the text.
    start: usize,
    offset: u32,
}

/// Why the engine stops.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stop {
    /// Its command has ended.
    Ended,
    /// There is enough for now.
    Enough,
    /// The group does not end, or ends where it cannot.
    Broken,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Taken {
    /// From the frame `start` on.
    Sound {
        start: usize,
        samples: Vec<f32>,
    },
    NotYet,
    /// Nothing follows: the text is over.
    End,
}

impl SpeechBuffer {
    /// For a text of `length` UTF-16 units that is spoken from `from` on. It is heard from the word at `word`, or from the
    /// first sound.
    pub fn new(length: u32, from: u32, word: Option<u32>, rate: f64) -> Self {
        Self {
            length,
            next: from,
            chunks: VecDeque::new(),
            words: Vec::new(),
            groups: Vec::new(),
            end: 0,
            whole: 0,
            position: 0,
            awaited: word,
            call: None,
            rate,
            ran_dry: false,
        }
    }

    // The engine.

    /// The command with this number makes sound now. Another one before it has ended.
    pub fn begin(&mut self, number: u64) {
        self.stop();
        self.call = Some(Call { number, start: self.whole, offset: self.next });
    }

    /// Where in the text the call speaks from; none when its command has ended.
    pub fn speaks_from(&self, number: u64) -> Option<u32> {
        self.call.as_ref().filter(|call| call.number == number).map(|call| call.offset)
    }

    /// Adds sound right after the one before it.
    pub fn add(&mut self, number: u64, samples: &[f32]) -> Result<(), Stop> {
        self.speaks_from(number).ok_or(Stop::Ended)?;
        if self.end - self.whole + samples.len() > LONGEST_GROUP * SAMPLE_RATE {
            self.stop();
            return Err(Stop::Broken);
        }
        if !samples.is_empty() {
            self.chunks.push_back(Chunk { start: self.end, samples: samples.into() });
            self.end += samples.len();
        }
        Ok(())
    }

    /// All sound of the text up to `end` is there. That offset, those of the words and their times count from the start of
    /// the call.
    pub fn complete(&mut self, number: u64, end: u32, words: Vec<TimedWord>) -> Result<(), Stop> {
        let call = self.call.as_ref().filter(|call| call.number == number).ok_or(Stop::Ended)?;
        let (offset, time) = (call.offset, call.start as f64 / SAMPLE_RATE as f64);
        let next = offset + end;
        if next <= self.next || next > self.length {
            self.stop();
            return Err(Stop::Broken);
        }
        self.groups.push(Group { offset: self.next, start: self.whole });
        (self.next, self.whole) = (next, self.end);
        let words = words.into_iter().map(|word| TimedWord {
            start_offset: offset + word.start_offset,
            end_offset: offset + word.end_offset,
            start: seconds(frame(time + word.start)),
            end: seconds(frame(time + word.end)),
        });
        self.words.extend(words);
        if let Some(awaited) = self.awaited {
            // What is before it is never heard, so it is not kept and is no sound ahead.
            let start = self.start_in_group(awaited);
            self.position = start.unwrap_or(self.whole).min(self.whole);
            self.awaited = self.awaited.filter(|_| start.is_none());
        }
        self.trim();
        if self.ahead() >= ENOUGH { Err(Stop::Enough) } else { Ok(()) }
    }

    /// No call makes sound any more, and what is no whole group goes. Where the user is stays.
    pub fn stop(&mut self) {
        self.call = None;
        let kept = self.chunks.partition_point(|chunk| chunk.start < self.whole);
        self.chunks.truncate(kept);
        self.end = self.whole;
    }

    /// The call with this number has returned.
    pub fn finish(&mut self, number: u64) {
        if self.speaks_from(number).is_some() {
            self.stop();
        }
    }

    pub fn is_being_made(&self) -> bool {
        self.call.is_some()
    }

    /// Whether it is time for another call.
    pub fn needs_more(&self) -> bool {
        self.call.is_none() && !self.is_made() && self.ahead() <= REFILL
    }

    /// The text is spoken to its end.
    pub fn is_made(&self) -> bool {
        self.next >= self.length
    }

    /// Seconds of listening until the end of the text; none until it is made.
    pub fn left(&self) -> Option<f64> {
        self.is_made().then(|| self.ahead())
    }

    fn ahead(&self) -> f64 {
        self.listening(self.end.saturating_sub(self.position))
    }

    /// The seconds that so many frames take at the rate that is heard.
    fn listening(&self, frames: usize) -> f64 {
        seconds(frames) / self.rate
    }

    // The player.

    /// Up to `count` samples from the frame `from` on, or from where the user is.
    pub fn take(&mut self, from: Option<usize>, count: usize) -> Taken {
        if self.awaited.is_some() {
            return Taken::NotYet;
        }
        let start = from.unwrap_or(self.position);
        if start >= self.end {
            return if self.is_made() { Taken::End } else { Taken::NotYet };
        }
        if self.ran_dry && !self.is_made() && self.listening(self.end - start) < AFTER_DRY {
            return Taken::NotYet;
        }
        let mut samples = Vec::new();
        for chunk in self.chunks.iter().skip_while(|chunk| chunk.end() <= start) {
            let Some(skipped) = (start + samples.len()).checked_sub(chunk.start) else { break };
            let part = &chunk.samples[skipped..];
            samples.extend_from_slice(&part[..part.len().min(count - samples.len())]);
            if samples.len() == count {
                break;
            }
        }
        if samples.is_empty() {
            // It was dropped already, and only a jump leads back there.
            return Taken::NotYet;
        }
        self.ran_dry = false;
        Taken::Sound { start, samples }
    }

    /// The player has played all it had.
    pub fn run_dry(&mut self) {
        self.ran_dry = true;
    }

    // The user.

    pub fn set_rate(&mut self, rate: f64) {
        self.rate = rate;
    }

    /// Where the user is, in seconds.
    pub fn position(&self) -> f64 {
        seconds(self.position)
    }

    /// The user is at `seconds`, heard or chosen. False where there is no sound, and then they stay.
    pub fn move_to(&mut self, seconds: f64) -> bool {
        let frame = frame(seconds);
        if self.awaited.is_some() || !(self.first()..=self.end).contains(&frame) {
            return false;
        }
        self.position = frame;
        self.trim();
        true
    }

    /// The words that are known, in their order.
    pub fn words(&self) -> &[TimedWord] {
        &self.words
    }

    /// The word that is spoken at `seconds`.
    pub fn word_at(&self, seconds: f64) -> Option<TimedWord> {
        self.words.iter().rfind(|word| word.start <= seconds && seconds < word.end).copied()
    }

    /// When the word at the offset starts, as long as there is sound of it from there on.
    pub fn start_of(&self, offset: u32) -> Option<f64> {
        self.start_in_group(offset).filter(|start| *start >= self.first()).map(seconds)
    }

    /// The first frame of the word at the offset, once its group is whole. If the engine told no time for it, or one of no
    /// length, that of the word before it in the group that has one, else of the group: at the end of the sound nothing would
    /// be left to hear.
    fn start_in_group(&self, offset: u32) -> Option<usize> {
        let group = self.groups.iter().rfind(|group| group.offset <= offset).filter(|_| offset < self.next)?;
        let is_timed =
            |word: &&TimedWord| (group.offset..=offset).contains(&word.start_offset) && word.end > word.start;
        Some(self.words.iter().rfind(is_timed).map_or(group.start, |word| frame(word.start)))
    }

    /// About where in the text the sound is `seconds` of it later, or earlier. `offset` is where it is now, and `speed` the
    /// one it is made with.
    pub fn estimate(&self, offset: u32, seconds: f64, speed: f64) -> u32 {
        let (first, last) = (self.words.first(), self.words.last());
        let timed = first.zip(last).filter(|(first, last)| last.end > first.start);
        let is_awaited = self.awaited.is_some();
        let (offset, seconds, pace) = match timed {
            None => (offset, seconds, UNITS_PER_SECOND * speed),
            Some((first, last)) => {
                let pace = f64::from(last.end_offset - first.start_offset) / (last.end - first.start);
                let target = self.position() + seconds;
                if is_awaited {
                    // The sound is not there yet, and the user is.
                    (offset, seconds, pace)
                } else if target > last.end {
                    (last.end_offset, target - last.end, pace)
                } else if target < first.start {
                    (first.start_offset, target - first.start, pace)
                } else {
                    (offset, seconds, pace)
                }
            }
        };
        // Beyond the numbers of `u32` the cast stops at its ends.
        ((f64::from(offset) + seconds * pace) as u32).min(self.length)
    }

    fn first(&self) -> usize {
        self.chunks.front().map_or(self.end, |chunk| chunk.start)
    }

    /// Drops what is too far back. What is no whole group stays, or its end could not be told.
    fn trim(&mut self) {
        let from = self.whole.min(self.position.saturating_sub(BACK * SAMPLE_RATE));
        let gone = self.chunks.partition_point(|chunk| chunk.end() <= from);
        self.chunks.drain(..gone);
        // Of those that begin before what is kept the last one stays: it is the one that is heard in part.
        let first = self.first();
        let gone = self.groups.partition_point(|group| group.start <= first).saturating_sub(1);
        self.groups.drain(..gone);
        let time = seconds(first);
        self.words.retain(|word| word.end > time);
    }
}

impl Chunk {
    fn end(&self) -> usize {
        self.start + self.samples.len()
    }
}

fn seconds(frame: usize) -> f64 {
    frame as f64 / SAMPLE_RATE as f64
}

/// The first frame that is not before `seconds`, so that a word is spoken where it starts.
fn frame(seconds: f64) -> usize {
    (seconds * SAMPLE_RATE as f64 - 1e-3).ceil().max(0.0) as usize
}
