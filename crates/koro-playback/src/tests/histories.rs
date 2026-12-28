//! Random histories: reports that are late, doubled or missing, notes that are stored late, and a library that changes in
//! between. `KORO_SEED=n cargo test any_history` tries others.

use super::*;

struct Random(u64);

impl Random {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let value = (self.0 ^ (self.0 >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        let value = (value ^ (value >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        value ^ (value >> 31)
    }

    fn below(&mut self, end: usize) -> usize {
        (self.next() % end as u64) as usize
    }

    fn one<T: Clone>(&mut self, of: &[T]) -> T {
        of[self.below(of.len())].clone()
    }
}

/// What the event may do to the places of the user.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Notes {
    Nothing,
    /// Of the entry that is held, where the sound is.
    Heard,
    Anything,
}

struct History {
    test: Test,
    random: Random,
    done: Vec<String>,
    /// Loads that were replaced.
    old: Vec<u64>,
    in_book: bool,
    /// Where the sound was when it was interrupted, or was put since by anything but the user.
    interrupted_at: Option<(Uuid, f64)>,
    /// Nothing goes wrong any more.
    ends: bool,
}

impl History {
    fn new(seed: u64) -> Self {
        let in_book = seed.is_multiple_of(2);
        let mut test = if in_book {
            book(&[Audio, Silent, Audio, Auxiliary, Picture, Audio])
        } else {
            collection(&[Audio, Silent, Audio, Audio, Audio])
        };
        test.stores = false;
        let mut random = Random(seed);
        if random.below(3) == 0 {
            test.break_audio(2);
        }
        Self { test, random, done: vec![], old: vec![], in_book, interrupted_at: None, ends: false }
    }

    fn whereabouts(&self) -> Vec<Option<Whereabouts>> {
        self.test.entries.iter().map(|&entry| self.test.library().whereabouts(entry).unwrap()).collect()
    }

    /// Sends the event and checks what it may do.
    fn send(&mut self, event: Event, notes: Notes) {
        self.done.push(format!("{event:?}"));
        // Sometimes the library cannot be read, and what is owed is noted with whatever comes next.
        let fails = !self.ends && self.random.below(60) == 0;
        let is_whole = self.random.below(2) == 0;
        self.test.shelf.fails.set(fails && is_whole);
        self.test.shelf.queue_fails.set(fails);
        let tapped = match &event {
            Event::Reader { reader, event: ReaderEvent::WordTapped(place) }
                if !fails && self.test.shown.readers.iter().any(|shown| shown.reader == *reader) =>
            {
                Some(place.clone())
            }
            _ => None,
        };
        if fails {
            self.done.push("which could not read the library".into());
        }
        let kind = event.clone();
        let is_behind = !self.test.told.0.lock().unwrap().is_empty();
        let shown = |test: &Test| test.shown.entry.map(|entry| (entry, test.shown.seconds));
        let sound_before = shown(&self.test);
        let last_before = self.test.library().playing_entry().unwrap();
        let finished = |test: &Test| {
            let entries = test.entries.iter().map(|&entry| test.library().entry(entry));
            entries.map(|entry| entry.is_ok_and(|entry| entry.finished_at.is_some())).collect::<Vec<_>>()
        };
        let finished_before = finished(&self.test);
        let sounds_now = self
            .test
            .shown
            .entry
            .and_then(|entry| self.test.library().track(entry).unwrap())
            .is_some_and(|track| track.file() == self.test.player.sound.as_ref().map(|sound| &sound.file));
        let notes = if self.test.machine.owes() { Notes::Anything } else { notes };
        let before = self.whereabouts();
        let was_wanted = self.test.shown.is_wanted;
        let was_waiting = was_wanted && matches!(self.test.shown.state, State::Waiting(_));
        let held = self.test.shown.entry;
        let number = self.test.player.sound.as_ref().map(|sound| sound.number);
        let starts = matches!(
            event,
            Event::Button { button: Button::Play, .. }
                | Event::Reader { event: ReaderEvent::WordTapped(_), .. }
                | Event::InterruptionEnded { resumes: true }
        );
        let stops = matches!(
            event,
            Event::Button { from: Source::MiniPlayer, button: Button::Pause | Button::Close }
                | Event::InterruptionBegan
                | Event::OutputLost
        );
        self.test.send(event);
        self.test.shelf.fails.set(false);
        self.test.shelf.queue_fails.set(false);
        if let Some(place) = tapped
            && let Some(track) = self.test.library().track(place.entry).unwrap()
            && let Some(sound) = &self.test.player.sound
            && let Some(word) = track.words.iter().find(|word| word.start_offset == place.offset)
            && self.test.shown.entry == Some(place.entry)
            && track.file() != Some(&sound.file)
        {
            panic!("{word:?} was tapped, and other audio plays: {:#?}", self.done);
        }
        if !fails {
            self.check_place(&kind, is_behind);
        }
        let sound_after = shown(&self.test);
        if notes == Notes::Nothing {
            let last = self.test.library().playing_entry().unwrap();
            assert_eq!(last, last_before, "nobody listened: {:#?}", self.done);
        }
        if finished(&self.test) != finished_before {
            let is_end = matches!(kind, Event::Sound { report: Report::Ended, .. });
            assert!(is_end && sounds_now, "it did not end: {:#?}", self.done);
        }
        match kind {
            Event::InterruptionBegan => self.interrupted_at = sound_after,
            Event::InterruptionEnded { .. } => {
                if !was_wanted && self.test.shown.is_wanted {
                    assert_eq!(sound_before, self.interrupted_at, "the user moved it since: {:#?}", self.done);
                }
            }
            Event::LibraryChanged(_) | Event::Sound { .. } => self.interrupted_at = sound_after,
            _ => {}
        }
        let test = &self.test;
        assert!(was_wanted || starts || !test.shown.is_wanted, "nothing starts by itself: {:#?}", self.done);
        assert!(!stops || !test.shown.is_wanted, "a stop holds: {:#?}", self.done);
        let sounds = test.player.sound.as_ref().is_some_and(|sound| sound.plays);
        assert!(!sounds || test.shown.is_wanted, "{:#?}", self.done);

        let after = self.whereabouts();
        for (index, (before, after)) in before.iter().zip(&after).enumerate() {
            let is_held = held == Some(self.test.entries[index]);
            let of_entry = |at: &Option<Whereabouts>| at.as_ref().map(|at| (at.place, at.listened_at));
            let is_allowed = notes == Notes::Anything || notes == Notes::Heard && is_held;
            assert!(is_allowed || of_entry(before) == of_entry(after), "{index}: {:#?}", self.done);
            let of_book = |at: &Option<Whereabouts>| at.as_ref().and_then(|at| at.book);
            // Any event can find the audio that the held entry waited for: it plays, and the book comes to it.
            let has_come = was_waiting
                && is_behind
                && self.test.player.sound.as_ref().is_some_and(|sound| sound.plays)
                && of_book(after).is_some_and(|(place, _)| Some(place.entry) == held);
            let is_allowed = notes != Notes::Nothing || has_come;
            assert!(is_allowed || of_book(before) == of_book(after), "{:#?}", self.done);
        }
        if let Some(number) = number
            && self.test.player.sound.as_ref().is_none_or(|sound| sound.number != number)
        {
            self.old.push(number);
        }
    }

    /// Where the user went is where their reader is, and the paused sound if that is what the reader controls.
    fn check_place(&self, event: &Event, is_behind: bool) {
        let test = &self.test;
        for reader in &test.shown.readers {
            let Some(along) = &reader.along else { continue };
            assert!(reader.follows && !reader.is_away && reader.controls_sound, "{:#?}", self.done);
            assert_eq!(Some(along.entry), test.shown.entry, "{:#?}", self.done);
            assert!(test.shown.word.as_ref().is_none_or(|word| word == along), "{:#?}", self.done);
        }
        let Event::Reader { reader, event: ReaderEvent::ReadTo(place) | ReaderEvent::PlaceChosen(place) } = event
        else {
            return;
        };
        let Some(reader) = test.shown.readers.iter().find(|shown| shown.reader == *reader) else { return };
        if test.shown.is_wanted && reader.controls_sound || reader.is_away || is_behind {
            return;
        }
        let track = test.library().track(place.entry).unwrap().unwrap();
        let on = |word: &&TimedWord| (word.start_offset..word.end_offset).contains(&place.offset);
        let Some(word) = track.words.iter().find(on).filter(|_| track.file().is_some()) else { return };
        assert_eq!(reader.entry, place.entry, "{:#?}", self.done);
        // The start of a chapter is the start of its audio.
        let is_there = word.start <= reader.seconds && reader.seconds < word.end;
        assert!(is_there, "{reader:?} is not at {word:?}: {:#?}", self.done);
    }

    fn step(&mut self) {
        let test = &self.test;
        let index = self.random.below(test.entries.len());
        let is_there = test.library().entry(test.entries[index]).is_ok();
        let reader = self.random.below(3) as u64;
        let offset = self.random.one(&[0, 3, 6, 12, 17, 21]);
        let from = self.random.one(&[Source::MiniPlayer, Source::System, Source::Reader(reader)]);
        self.test.now += self.random.one(&[0, 10, 700, 5_000]);
        match self.random.below(30) {
            0..=2 if is_there => {
                let place = self.test.place(index, offset);
                let is_chosen = self.random.below(2) == 0;
                // The other reader of a book is opened over it.
                let book = self.test.book_id(index);
                let event = ReaderEvent::Opened { book, place, is_chosen };
                self.send(Event::Reader { reader, event }, Notes::Nothing);
            }
            3 => {
                let event = self.random.one(&[0, 1, 2]);
                let event = match event {
                    0 => ReaderEvent::Closed,
                    1 => ReaderEvent::Shown,
                    _ => ReaderEvent::LinkFollowed,
                };
                self.send(Event::Reader { reader, event }, Notes::Nothing);
            }
            4..=6 if is_there => {
                let place = self.test.place(index, offset);
                // The text could be another one by the time it is told.
                let event = match self.random.below(5) {
                    0 | 1 => ReaderEvent::ReadTo(place),
                    2 => ReaderEvent::PlaceChosen(place),
                    3 => ReaderEvent::WentBack(place),
                    _ => ReaderEvent::WordTapped(place),
                };
                self.send(Event::Reader { reader, event }, Notes::Anything);
            }
            7 if is_there => {
                let place = self.test.place(index, offset);
                self.send(Event::Reader { reader, event: ReaderEvent::ChapterOpened(place) }, Notes::Nothing);
            }
            8..=10 => self.press(from, Button::Play),
            11 => self.press(from, Button::Pause),
            12 => {
                let button = self.random.one(&[Button::Next, Button::Previous, Button::Confirm, Button::Decline]);
                self.press(from, button);
            }
            13 => {
                let anywhere = self.random.below(110) as f64;
                let seconds = self.random.one(&[anywhere, LENGTH]);
                // The bar can have shown another one.
                let shown = match from {
                    Source::Reader(id) => {
                        self.test.shown.readers.iter().find(|one| one.reader == id).map(|one| one.entry)
                    }
                    _ => self.test.shown.entry,
                };
                let entry = self.random.one(&[shown, shown, shown, None]).unwrap_or(self.test.entries[index]);
                let there = self.test.library().entry(entry).map(|entry| entry.text);
                let text = there.unwrap_or_else(|_| TextIdentity { version: 1, hash: "gone".into() });
                let button = self.random.one(&[
                    Button::Seek { entry, to: Target::Seconds(seconds) },
                    Button::Seek { entry, to: Target::Offset { offset, text } },
                    Button::Skip(15.0),
                    Button::Skip(-30.0),
                    Button::SetRate(2.0),
                ]);
                self.press(from, button);
            }
            14 => {
                if self.random.below(4) == 0 {
                    self.press(Source::MiniPlayer, Button::Close);
                }
            }
            15 => {
                let resumes = self.random.below(2) == 0;
                let event = self.random.one(&[0, 1, 1, 2, 3]);
                match event {
                    0 => self.send(Event::InterruptionBegan, Notes::Heard),
                    // What was opened meanwhile is noted with the start.
                    1 => self.send(Event::InterruptionEnded { resumes }, Notes::Heard),
                    2 => self.send(Event::OutputLost, Notes::Heard),
                    _ => self.send(Event::WentToBackground, Notes::Heard),
                }
            }
            16..=22 => self.sound(),
            23..=24 => self.settle(),
            25..=26 => self.change(index, offset),
            27 => {
                self.done.push("stored".into());
                let before = self.whereabouts();
                self.test.library().store().unwrap();
                assert_eq!(self.whereabouts(), before, "storing changes no place: {:#?}", self.done);
            }
            _ => self.tell(),
        }
    }

    fn press(&mut self, from: Source, button: Button) {
        let notes = match button {
            Button::SetRate(_) | Button::Decline => Notes::Nothing,
            // Where there is only text it is a place the user chose.
            Button::Seek { to: Target::Offset { .. }, .. } => Notes::Anything,
            Button::Pause | Button::Close | Button::Seek { .. } | Button::Skip(_) => Notes::Heard,
            _ => Notes::Anything,
        };
        self.send(Event::Button { from, button }, notes);
    }

    /// The app reports, rightly or not.
    fn sound(&mut self) {
        let wrong = self.random.one(&[Report::Ended, Report::Time(88.0), Report::Loaded(Some(3.0)), Report::Failed]);
        if self.random.below(4) == 0
            && let Some(&number) = self.old.last()
        {
            let commands = self.test.machine.number();
            self.send(Event::Sound { number, report: wrong }, Notes::Nothing);
            assert_eq!(self.test.machine.number(), commands, "an old report does nothing: {:#?}", self.done);
            return;
        }
        let step = self.random.one(&[1.0, 4.0, 30.0]);
        let Some(sound) = &mut self.test.player.sound else { return };
        let number = sound.number;
        if !sound.is_ready {
            return;
        }
        if sound.seek.is_some() && sound.plays && sound.seconds >= LENGTH {
            // The player is at the end before it tells that it was sought.
            sound.plays = false;
            self.send(Event::Sound { number, report: Report::Ended }, Notes::Anything);
            let test = &self.test;
            let goes_on = test.player.sound.as_ref().is_some_and(|sound| sound.number == number);
            assert!(!goes_on || !test.shown.is_wanted, "it stands at the end: {:#?}", self.done);
            return;
        }
        if sound.seek.is_some() {
            // From before the seek, with a number that is right.
            let shown = self.test.shown.seconds;
            let report = if self.random.below(2) == 0 { Report::Ended } else { Report::Time(99.0) };
            if self.test.now < self.test.sought_at() + 2_000 {
                self.send(Event::Sound { number, report }, Notes::Nothing);
                assert_eq!(self.test.shown.seconds, shown, "{:#?}", self.done);
            }
            return;
        }
        if !sound.plays {
            // Rounded, or from before the pause.
            let shown = self.test.shown.seconds;
            self.send(Event::Sound { number, report: Report::Time(7.0) }, Notes::Nothing);
            assert_eq!(self.test.shown.seconds, shown, "{:#?}", self.done);
            return;
        }
        sound.seconds += step;
        if sound.seconds >= LENGTH {
            (sound.seconds, sound.plays) = (LENGTH, false);
            self.send(Event::Sound { number, report: Report::Ended }, Notes::Anything);
            // Told twice.
            let commands = self.test.machine.number();
            self.send(Event::Sound { number, report: Report::Ended }, Notes::Nothing);
            assert_eq!(self.test.machine.number(), commands, "{:#?}", self.done);
            return;
        }
        let seconds = sound.seconds;
        self.send(Event::Sound { number, report: Report::Time(seconds) }, Notes::Heard);
        if self.random.below(3) == 0 && !self.test.machine.is_unsure() {
            // An earlier one is late.
            let shown = self.test.shown.seconds;
            self.send(Event::Sound { number, report: Report::Time(seconds / 2.0) }, Notes::Heard);
            assert!(self.test.shown.seconds == shown || !self.test.shown.can_seek, "{:#?}", self.done);
            return;
        }
        assert_eq!(self.test.shown.seconds, seconds, "{:#?}", self.done);
    }

    /// One thing the player had to do is done. Sometimes nobody tells that a seek is.
    fn settle(&mut self) {
        let Some(sound) = &mut self.test.player.sound else { return };
        if !sound.is_ready {
            let is_broken = self.test.broken.contains(&sound.file);
            sound.is_ready = !is_broken;
            let number = sound.number;
            if is_broken {
                self.send(Event::Sound { number, report: Report::Failed }, Notes::Anything);
            } else {
                // A place beyond the end is put right.
                let notes = if self.test.shown.seconds > LENGTH { Notes::Heard } else { Notes::Nothing };
                self.send(Event::Sound { number, report: Report::Loaded(Some(LENGTH)) }, notes);
            }
        } else if let Some(number) = sound.seek.take() {
            if self.random.below(4) == 0 {
                self.done.push("a seek ended, and nobody told".into());
                self.test.now += 2_000;
            } else {
                self.send(Event::Sound { number, report: Report::Sought }, Notes::Nothing);
            }
        }
    }

    fn change(&mut self, index: usize, offset: u32) {
        let id = self.test.entries[index];
        let Ok(entry) = self.test.library().entry(id) else { return };
        let what = self.random.below(7);
        self.done.push(format!("change {what} of {index} at {offset}"));
        match what {
            0 | 1 if entry.text_length > 0 && entry.text_length == END => {
                let pace = self.random.one(&[1.0, 0.5]);
                // The length of the audio stays, whatever its words say.
                let count = self.random.one(&[4, 4, 2]);
                self.test.install_words(id, even_words(pace)[..count].to_vec());
            }
            2 if matches!(entry.audio, AudioState::Here(_)) => self.test.library().free_audio(id).unwrap(),
            3 if !self.in_book => {
                let body = self.random.one(&["New: alpha beta gamma delta", TEXT]);
                self.test.edit(id, body);
            }
            4 if entry.text_length == END => {
                let later = self.random.one(&[-60_000, 0, 60_000]);
                self.test.arrive(index, offset, None, later);
            }
            5 if !self.in_book && self.random.below(3) == 0 => self.test.library().delete_entry(id).unwrap(),
            _ => self.test.set_plays_on(self.random.below(2) == 0),
        }
    }

    /// The word that sounds stays the same, whatever audio came.
    fn tell(&mut self) {
        let shown = self.test.shown.clone();
        let told = std::mem::take(&mut *self.test.told.0.lock().unwrap());
        for changes in told {
            self.send(Event::LibraryChanged(changes), Notes::Heard);
        }
        let now = &self.test.shown;
        if shown.is_wanted && now.is_wanted && shown.entry == now.entry && self.in_book {
            let word = |shown: &Shown| shown.word.as_ref().map(|word| word.start);
            // The words of the new audio can stop before it.
            let track = self.test.library().track(shown.entry.unwrap()).unwrap().unwrap();
            let has_word = track.words.iter().any(|timed| Some(timed.start_offset) == word(&shown));
            if has_word && word(now).is_some() {
                assert_eq!(word(&shown), word(now), "{:#?}", self.done);
            }
        }
    }

    /// Everything is told and done: nothing hangs, and what is stored is where the sound is.
    fn end(&mut self) {
        self.ends = true;
        for _ in 0..40 {
            self.settle();
            self.tell();
        }
        self.press(Source::MiniPlayer, Button::Play);
        for _ in 0..40 {
            self.settle();
            self.tell();
        }
        let shown = &self.test.shown;
        assert_ne!(shown.state, State::Preparing, "{:#?}", self.done);
        self.press(Source::MiniPlayer, Button::Pause);
        self.test.library().store().unwrap();
        let test = &self.test;
        assert!(!test.library().has_notes());
        let Some(id) = test.shown.entry.filter(|_| test.has_mini_player()) else { return };
        assert_eq!(test.library().playing_entry().unwrap(), Some(id), "{:#?}", self.done);
        if let Some(sound) = &test.player.sound {
            assert_eq!(test.shown.seconds, sound.seconds, "{:#?}", self.done);
            let track = test.library().track(id).unwrap().unwrap();
            // One that was heard to its end starts over, which is not noted.
            let start = track.start.filter(|start| *start <= LENGTH - 0.5 || sound.seconds > 0.0).unwrap_or(0.0);
            assert!((start - sound.seconds).abs() <= 0.1, "{track:?} {:#?}", self.done);
            if self.in_book && track.is_primary {
                assert_eq!(track.at.book.unwrap().0.entry, id, "{:#?}", self.done);
            }
        }
    }
}

impl Test {
    /// When the seek that is open began.
    fn sought_at(&self) -> u64 {
        self.machine.seek_ends_at().map_or(0, |at| at - 2_000)
    }
}

#[test]
fn any_history_keeps_the_place_and_plays_what_is_shown() {
    let start = std::env::var("KORO_SEED").map_or(0, |seed| seed.parse().unwrap());
    let count = std::env::var("KORO_COUNT").map_or(60, |count| count.parse().unwrap());
    for seed in start..start + count {
        let mut history = History::new(seed);
        for _ in 0..60 {
            let run = std::panic::AssertUnwindSafe(|| history.step());
            if let Err(panic) = std::panic::catch_unwind(run) {
                eprintln!("seed {seed}: {:#?}", history.done);
                std::panic::resume_unwind(panic);
            }
        }
        history.end();
    }
}
