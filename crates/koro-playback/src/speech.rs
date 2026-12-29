//! The sound of one text that is being spoken. It has no thread and no engine: one side adds what the engine gives, the other
//! takes it, and the machine says where the user is.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use koro_book::{TextIdentity, TimedWord};
use koro_library::{Speech, Uuid};

use crate::sentences::{sentence_start, text_from, units, word_at};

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
/// Sound counts for good once its group is whole: only then the last times of its words are known, and where in the text to go on.
/// Until then the engine tells early ones, to show what is heard. Of a call that is stopped the rest is dropped and made again.
pub struct SpeechBuffer {
    /// Of the text, in UTF-16 units.
    length: u32,
    /// Where the next call goes on in the text.
    next: u32,
    chunks: VecDeque<Chunk>,
    /// Their times are those of whole frames, as all times here, so that a word is found at the frame it starts at.
    words: Vec<TimedWord>,
    /// Those of the group that is not whole, as far as the engine has told of them. They show where the user is, and lead nowhere.
    early: Vec<TimedWord>,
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
    is_broken: bool,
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
            early: Vec::new(),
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
        self.call = Some(Call { number, start: self.whole, offset: self.next, is_broken: false });
    }

    /// The engine of this call has failed, and another one takes it over from the last whole group on. False when there is nothing
    /// to take over: the command has ended or the text is spoken.
    pub fn begin_again(&mut self, number: u64) -> bool {
        let goes_on = self.live(number).is_ok() && !self.is_made();
        if goes_on {
            self.begin(number);
        }
        goes_on
    }

    /// Where in the text the call speaks from; none when its command has ended.
    pub fn speaks_from(&self, number: u64) -> Option<u32> {
        self.call.as_ref().filter(|call| call.number == number).map(|call| call.offset)
    }

    /// Adds sound right after the one before it.
    pub fn add(&mut self, number: u64, samples: &[f32]) -> Result<(), Stop> {
        self.live(number)?;
        if self.end - self.whole + samples.len() > LONGEST_GROUP * SAMPLE_RATE {
            return Err(self.break_off());
        }
        if !samples.is_empty() {
            self.chunks.push_back(Chunk { start: self.end, samples: samples.into() });
            self.end += samples.len();
        }
        Ok(())
    }

    /// The first estimate for a word whose sound is there, counted from the start of the call.
    pub fn early(&mut self, number: u64, word: TimedWord) -> Result<(), Stop> {
        let call = self.live(number)?;
        let word = timed(call, word);
        if word.start_offset >= self.next && word.end_offset <= self.length {
            // Those that were heard before a pause can be there still, and are spoken at other times now. One stays while it is on the
            // same side of this word in the text and in the sound.
            self.early.retain(|old| {
                old.end_offset <= word.start_offset && old.start <= word.start
                    || old.start_offset >= word.end_offset && old.start >= word.end
            });
            let at = self.early.partition_point(|old| old.start_offset < word.start_offset);
            self.early.insert(at, word);
        }
        Ok(())
    }

    /// All sound of the text up to `end` is there. That offset, those of the words and their times count from the start of
    /// the call.
    pub fn complete(&mut self, number: u64, end: u32, words: Vec<TimedWord>) -> Result<(), Stop> {
        let call = self.live(number)?;
        let next = call.offset + end;
        let words: Vec<_> = words.into_iter().map(|word| timed(call, word)).collect();
        if next <= self.next || next > self.length {
            return Err(self.break_off());
        }
        self.words.extend(words);
        self.early.clear();
        self.groups.push(Group { offset: self.next, start: self.whole });
        (self.next, self.whole) = (next, self.end);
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
        self.drop_rest();
    }

    fn live(&self, number: u64) -> Result<&Call, Stop> {
        let call = self.call.as_ref().filter(|call| call.number == number).ok_or(Stop::Ended)?;
        if call.is_broken { Err(Stop::Broken) } else { Ok(call) }
    }

    /// The call stays until it returns, or nobody would hear of its failure.
    fn break_off(&mut self) -> Stop {
        if let Some(call) = &mut self.call {
            call.is_broken = true;
        }
        self.drop_rest();
        Stop::Broken
    }

    fn drop_rest(&mut self) {
        let kept = self.chunks.partition_point(|chunk| chunk.start < self.whole);
        self.chunks.truncate(kept);
        self.end = self.whole;
        // What was heard stays known, or a pause would lead back to the start of the group.
        let position = self.position();
        self.early.retain(|word| word.start <= position);
    }

    /// The call with this number has returned. Says whether it did what it had to; none when its command had ended.
    pub fn finish(&mut self, number: u64) -> Option<bool> {
        let call = self.call.take_if(|call| call.number == number)?;
        self.drop_rest();
        Some(self.next > call.offset && !call.is_broken)
    }

    /// Whether the word to start at is not there yet.
    pub fn is_awaited(&self) -> bool {
        self.awaited.is_some()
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

    /// Where the sound ends, in seconds; none until it is made.
    pub fn end(&self) -> Option<f64> {
        self.is_made().then(|| seconds(self.end))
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

    /// The words that are known, the last one first.
    fn known(&self) -> impl Iterator<Item = &TimedWord> {
        self.early.iter().rev().chain(self.words.iter().rev())
    }

    /// The last word that has begun at `seconds`.
    pub fn last_word_at(&self, seconds: f64) -> Option<TimedWord> {
        self.known().find(|word| word.start <= seconds).copied()
    }

    /// The word that is spoken at `seconds`.
    pub fn word_at(&self, seconds: f64) -> Option<TimedWord> {
        self.known().find(|word| word.start <= seconds && seconds < word.end).copied()
    }

    /// Where in the text the sound is at `seconds`: at the last word that has begun, or the start of its group.
    pub fn offset_at(&self, seconds: f64) -> u32 {
        let at = frame(seconds);
        let begun = self.groups.iter().rfind(|group| group.start <= at).map_or(self.next, |group| group.offset);
        let group = if at >= self.whole { self.next } else { begun };
        let word = self.last_word_at(seconds).map_or(0, |word| word.start_offset);
        group.max(word)
    }

    /// When the word at the offset starts, as long as there is sound of it from there on.
    pub fn start_of(&self, offset: u32) -> Option<f64> {
        let start = self.start_in_group(offset).filter(|_| self.awaited.is_none());
        start.filter(|start| *start >= self.first()).map(seconds)
    }

    /// The first frame of the word at the offset, once its group is whole. If the engine told no time for it, or one of no
    /// length, that of the word before it in the group that has one, else of the group: at the end of the sound nothing would
    /// be left to hear.
    fn start_in_group(&self, offset: u32) -> Option<usize> {
        let group = self.groups.iter().rfind(|group| group.offset <= offset).filter(|_| offset < self.next)?;
        if offset == 0 {
            // With the pause before the first word.
            return Some(group.start);
        }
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
        go_on(offset, seconds * pace, self.length)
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

/// A word of this call, on the line of time and in the text of the buffer.
fn timed(call: &Call, word: TimedWord) -> TimedWord {
    let time = seconds(call.start);
    TimedWord {
        start_offset: call.offset + word.start_offset,
        end_offset: call.offset + word.end_offset,
        start: seconds(frame(time + word.start)),
        end: seconds(frame(time + word.end)),
    }
}

fn seconds(frame: usize) -> f64 {
    frame as f64 / SAMPLE_RATE as f64
}

/// The first frame that is not before `seconds`, so that a word is spoken where it starts.
fn frame(seconds: f64) -> usize {
    (seconds * SAMPLE_RATE as f64 - 1e-3).ceil().max(0.0) as usize
}

/// The same before anything is spoken.
pub fn estimate(offset: u32, seconds: f64, speed: f64, length: u32) -> u32 {
    go_on(offset, seconds * UNITS_PER_SECOND * speed, length)
}

fn go_on(offset: u32, units: f64, length: u32) -> u32 {
    // Beyond the numbers of `u32` the cast stops at its ends.
    ((f64::from(offset) + units) as u32).min(length)
}

/// A text that is spoken, from one `Speak` on. The engine and the player each have a thread of their own, and the machine
/// another one: nobody holds the buffer for longer than it takes to copy a block.
pub struct Spoken {
    pub entry: Uuid,
    pub identity: TextIdentity,
    text: String,
    pub speech: Speech,
    from: u32,
    /// The word it starts at, which is where the user is until it is there.
    word: (u32, u32),
    buffer: Mutex<SpeechBuffer>,
}

impl Spoken {
    /// From the word at `offset` on, or the next one.
    pub fn new(entry: Uuid, (identity, text): (TextIdentity, String), speech: Speech, offset: u32, rate: f64) -> Self {
        let length = units(&text);
        let word = word_at(&text, offset);
        let awaited = (word.0 > 0).then_some(word.0);
        let from = sentence_start(&text, word.0);
        let buffer = SpeechBuffer::new(length, from, awaited, rate);
        Self { entry, identity, text, speech, from, word, buffer: Mutex::new(buffer) }
    }

    pub fn buffer(&self) -> MutexGuard<'_, SpeechBuffer> {
        self.buffer.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Its first sound is that of the text.
    pub fn is_from_start(&self) -> bool {
        self.from == 0
    }

    /// The text that the call with this number has to speak; none when its command has ended.
    pub fn text_for(&self, number: u64) -> Option<&str> {
        self.buffer().speaks_from(number).map(|offset| text_from(&self.text, offset))
    }

    /// The start of the word at `offset`, or of the one that is nearest.
    pub fn word_start(&self, offset: u32) -> u32 {
        word_at(&self.text, offset).0
    }

    /// Where in the text the user is.
    pub fn offset(&self) -> u32 {
        let buffer = self.buffer();
        if buffer.is_awaited() { self.word.0 } else { buffer.offset_at(buffer.position()) }
    }

    /// The word that is spoken there. When the sound `rests` in a silence it is the one before.
    pub fn range(&self, rests: bool) -> Option<(u32, u32)> {
        let buffer = self.buffer();
        if buffer.is_awaited() {
            return Some(self.word);
        }
        let now = buffer.position();
        let last = || buffer.last_word_at(now).filter(|_| rests);
        buffer.word_at(now).or_else(last).map(|word| (word.start_offset, word.end_offset))
    }
}

/// What is spoken now, for the threads of the engine and of the player. The machine says what that is.
#[derive(Default)]
pub struct Speeches(Mutex<Vec<(u64, Arc<Spoken>)>>);

impl Speeches {
    /// What is spoken no more ends: the engine can still be at it, and has the buffer until its call returns.
    pub(crate) fn set(&self, spoken: Vec<(u64, Arc<Spoken>)>) {
        let mut all = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        for (_, old) in std::mem::replace(&mut *all, spoken) {
            if !all.iter().any(|(_, new)| Arc::ptr_eq(&old, new)) {
                old.buffer().stop();
            }
        }
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.0.lock().unwrap_or_else(PoisonError::into_inner).is_empty()
    }

    /// What the `Speak` with this number plays; none when it has ended.
    pub fn of(&self, speak: u64) -> Option<Arc<Spoken>> {
        self.find(|(number, _)| *number == speak)
    }

    /// What the `Make` with this number is for; none when it has ended.
    pub fn made_by(&self, make: u64) -> Option<Arc<Spoken>> {
        self.find(|(_, spoken)| spoken.buffer().speaks_from(make).is_some())
    }

    fn find(&self, fits: impl Fn(&(u64, Arc<Spoken>)) -> bool) -> Option<Arc<Spoken>> {
        let all = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        all.iter().find(|one| fits(one)).map(|(_, spoken)| spoken.clone())
    }
}
