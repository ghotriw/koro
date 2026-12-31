//! The texts that are open: reading in them, and going with the sound.

use koro_library::{Progress, Result, Track, Uuid};

use super::{Held, Moved, Phase, Reader, SAVED, Start, Turn};
use crate::shown::{Go, SpokenWord};
use crate::{Place, ReaderEvent, ReaderId, Source};

impl Reader {
    /// Puts it where the audio of its place starts, by default at the word there.
    pub(super) fn rest(&mut self, track: &Track, start: Option<f64>) {
        let offset = if self.place.text == track.text { self.place.offset } else { 0 };
        self.moved = None;
        self.set_seconds(track, start.or_else(|| track.resume_time(offset)).unwrap_or(0.0));
        if self.length.is_none() && track.text_length > 0 {
            self.share = f64::from(offset.min(track.text_length)) / f64::from(track.text_length);
        }
    }

    /// The user moved it.
    fn move_to(&mut self, track: &Track, seconds: f64) {
        self.set_seconds(track, seconds);
        let offset = track.offset_at(self.seconds, self.length).unwrap_or(0);
        self.moved = Some(Moved { audio: track.audio_hash.clone(), offset });
    }

    fn set_seconds(&mut self, track: &Track, seconds: f64) {
        self.length = track.file().and(track.words.iter().map(|word| word.end).reduce(f64::max));
        self.seconds = self.length.map_or(seconds, |length| seconds.clamp(0.0, length));
        self.share = self.length.filter(|length| *length > 0.0).map_or(0.0, |length| self.seconds / length);
    }

    /// Where the user moved it is at the same word in other audio, and nowhere in another text.
    pub(super) fn refresh(&mut self, track: &Track) {
        let Some(moved) = self.moved.take() else { return };
        if moved.audio == track.audio_hash {
            self.moved = Some(moved);
            return;
        }
        match track.resume_time(moved.offset).filter(|_| self.place.text == track.text && track.file().is_some()) {
            Some(seconds) => {
                self.set_seconds(track, seconds);
                self.moved = Some(Moved { audio: track.audio_hash.clone(), ..moved });
            }
            None => self.rest(track, None),
        }
    }

    /// Whether what is held is a part of the text it shows.
    pub(super) fn shows(&self, held: &Held) -> bool {
        match self.book {
            Some(book) => held.track.in_book && held.track.is_primary && held.track.folder == book,
            None => self.place.entry == held.track.id,
        }
    }

    /// Whether its bar controls the sound: that of the spoken chapter while it follows, else of the one that is read.
    pub(super) fn controls(&self, held: &Held) -> bool {
        self.shows(held) && (self.follows || self.place.entry == held.track.id)
    }
}

impl Turn<'_> {
    /// Moves where a reader begins that does not have the sound.
    pub(super) fn move_reader(&mut self, from: Source, to: impl FnOnce(&Reader) -> Option<f64>) -> Result<()> {
        let Source::Reader(id) = from else { return Ok(()) };
        let Some(reader) = self.machine.reader(id) else { return Ok(()) };
        let Some(track) = self.library.track(reader.place.entry)? else { return Ok(()) };
        reader.refresh(&track);
        if let Some(seconds) = to(reader).filter(|seconds| seconds.is_finite())
            && track.file().is_some()
        {
            reader.move_to(&track, seconds);
        }
        Ok(())
    }

    /// The user of `from` goes with the sound. Outside a reader that is every reader of the text.
    pub(super) fn follow(&mut self, from: Source, comes_back: bool) {
        let Some(held) = &self.machine.held else { return };
        for reader in &mut self.machine.readers {
            let is_meant = match from {
                Source::Reader(id) => reader.id == id,
                _ => reader.shows(held),
            };
            if is_meant {
                reader.follows = true;
                reader.moved = None;
                reader.is_away &= !comes_back;
            }
        }
    }

    /// The text goes with the paused sound. While it plays the word says where.
    pub(super) fn go(&mut self, from: Source) {
        let Some(held) = self.machine.held.as_ref().filter(|held| !held.wants) else { return };
        let place = held.place();
        self.machine.number += 1;
        let number = self.machine.number;
        for reader in &mut self.machine.readers {
            let is_meant = from == Source::Reader(reader.id) || reader.shows(held);
            if is_meant && reader.follows && !reader.is_away {
                reader.go = Some(Go { number, place: place.clone() });
                (reader.at, reader.along) = (Some(place.entry), None);
            }
        }
    }

    /// Works out where the text of each reader is taken, after all else.
    pub(super) fn go_along(&mut self) {
        for reader in &mut self.machine.readers {
            let held = self.machine.held.as_ref().filter(|held| held.track.text_length > 0);
            let Some(held) = held.filter(|held| reader.follows && !reader.is_away && reader.controls(held)) else {
                reader.along = None;
                continue;
            };
            let (entry, text) = (held.track.id, &held.track.text);
            let range = match held.word() {
                Some(word) => Some(word),
                None if held.sound.is_none() || held.rest_offset().is_some() => {
                    let offset = held.offset().min(held.track.text_length - 1);
                    Some((offset, offset + 1))
                }
                // Between two words it stays at the last one.
                None => match &reader.along {
                    Some(along) if along.entry == entry && along.text == *text => Some((along.start, along.end)),
                    _ => (reader.at != Some(entry)).then_some((0, 1)),
                },
            };
            reader.along = range.map(|(start, end)| SpokenWord { entry, start, end, text: text.clone() });
            if reader.along.is_some() {
                reader.at = Some(entry);
            }
        }
    }

    pub(super) fn read(&mut self, id: ReaderId, event: ReaderEvent) -> Result<()> {
        if let ReaderEvent::Opened { book, place, is_chosen } = event {
            return self.open_reader(id, book, place, is_chosen);
        }
        let Some(index) = self.machine.readers.iter().position(|reader| reader.id == id) else { return Ok(()) };
        match event {
            ReaderEvent::Opened { .. } => Ok(()),
            ReaderEvent::Closed => {
                self.machine.readers.remove(index);
                self.leave_preview()
            }
            ReaderEvent::Shown => {
                let reader = self.machine.readers.remove(index);
                self.machine.readers.push(reader);
                Ok(())
            }
            ReaderEvent::ReadTo(place) => self.read_in(id, place, false, true),
            ReaderEvent::PlaceChosen(place) => self.read_in(id, place, true, true),
            ReaderEvent::ChapterOpened(place) => self.read_in(id, place, true, false),
            ReaderEvent::WordTapped(place) => self.tap(id, &place),
            ReaderEvent::LinkFollowed => {
                self.machine.readers[index].is_away = true;
                self.machine.readers[index].at = None;
                Ok(())
            }
            ReaderEvent::WentBack(place) if self.machine.readers[index].is_away => {
                self.machine.readers[index].is_away = false;
                self.machine.readers[index].at = Some(place.entry);
                Ok(())
            }
            ReaderEvent::WentBack(place) => self.read_in(id, place, true, true),
            ReaderEvent::ReturnedToLink(place) => {
                let read_on = !self.machine.readers[index].is_away;
                self.read_in(id, place, true, read_on)
            }
        }
    }

    fn open_reader(&mut self, id: ReaderId, book: Option<Uuid>, place: Place, is_chosen: bool) -> Result<()> {
        self.machine.readers.retain(|reader| reader.id != id);
        let entry = place.entry;
        let mut reader = Reader {
            id,
            book,
            place,
            follows: false,
            is_away: false,
            seconds: 0.0,
            moved: None,
            length: None,
            share: 0.0,
            go: None,
            along: None,
            at: Some(entry),
            known: (Uuid::nil(), None),
        };
        let played = self.machine.held.as_ref().filter(|held| held.has_played && reader.shows(held));
        // What waits for its audio leads only the readers of its own chapter.
        reader.follows = !is_chosen
            && played.is_some_and(|held| match held.phase {
                Phase::Waiting if held.wants => held.track.id == reader.place.entry,
                _ => held.wants || held.place() == reader.place,
            });
        let place = reader.place.clone();
        self.machine.readers.push(reader);
        self.rest_reader(id, !is_chosen)?;
        let Some(track) = self.library.track(entry)? else { return Ok(()) };
        if let Some(reader) = self.machine.reader(id) {
            reader.known = (entry, track.at.place);
        }
        // Playing in the same folder, the player says where that resumes.
        let plays_there =
            self.machine.held.as_ref().is_some_and(|held| held.wants && held.track.folder == track.folder);
        if !plays_there {
            self.note(&[Progress::Opened { entry }])?;
        }
        if is_chosen {
            return self.read_to(&place, true, false);
        }
        self.preview(&place)
    }

    /// Loads the audio of a text that was opened, paused, so that its bar shows it. The player stays with an entry that was
    /// played.
    fn preview(&mut self, place: &Place) -> Result<()> {
        let held = self.machine.held.as_ref();
        if held.is_some_and(|held| held.has_played || held.track.id == place.entry && held.sound.is_some()) {
            return Ok(());
        }
        let Some(track) = self.library.track(place.entry)?.filter(|track| track.file().is_some()) else {
            return Ok(());
        };
        let is_saved = track.at.place.is_none_or(|(offset, _)| offset == place.offset) || track.text != place.text;
        self.load(track.id, if is_saved { None } else { track.resume_time(place.offset) }, false)?;
        if !is_saved {
            self.wait_to_note();
        }
        Ok(())
    }

    /// The reader in front gets the player, as when it is opened.
    pub(super) fn open_last_reader(&mut self) -> Result<()> {
        let Some(place) = self.machine.readers.last().map(|reader| reader.place.clone()) else { return Ok(()) };
        self.preview(&place)
    }

    /// An entry that was only opened goes with the last reader that shows it.
    fn leave_preview(&mut self) -> Result<()> {
        let Some(held) = self.machine.held.as_ref().filter(|held| !held.has_played) else { return Ok(()) };
        if self.machine.readers.iter().any(|reader| reader.shows(held)) {
            return Ok(());
        }
        self.let_go();
        self.open_last_reader()
    }

    /// Whether what the user reads is a text whose audio plays or loads: then the audio leads, and reading in it changes
    /// nothing. A chapter that waits for its audio leads nowhere, and that can take long.
    fn plays(&self, track: &Track) -> bool {
        let held = self.machine.held.as_ref();
        held.is_some_and(|held| held.wants && held.phase != Phase::Waiting && held.is_in_text_of(track))
    }

    /// Whether the user wants this entry to play, and it waits for its audio.
    fn is_awaited(&self, track: &Track) -> bool {
        let held = self.machine.held.as_ref();
        held.is_some_and(|held| held.wants && held.phase == Phase::Waiting && held.track.id == track.id)
    }

    pub(super) fn read_in(&mut self, id: ReaderId, place: Place, is_named: bool, is_reading: bool) -> Result<()> {
        let Some(track) = self.library.track(place.entry)? else { return Ok(()) };
        let (plays, is_awaited) = (self.plays(&track), self.is_awaited(&track));
        let Some(reader) = self.machine.reader(id) else { return Ok(()) };
        reader.at = Some(place.entry);
        if plays && reader.is_away {
            // Its place is still the one before the link.
            return Ok(());
        }
        if reader.place.entry != place.entry {
            reader.known = (track.id, track.at.place);
        }
        reader.place = place.clone();
        if plays {
            return self.rest_reader(id, false);
        }
        // The text goes along once the awaited audio is there.
        reader.follows &= is_awaited && !reader.is_away;
        reader.is_away = false;
        self.read_to(&place, is_named, is_reading)?;
        self.rest_reader(id, false)
    }

    /// The user reads at `place`, and the paused audio goes there. A chapter that was only opened is not read yet, and the
    /// place is not noted: it would be the newest one on every device.
    fn read_to(&mut self, place: &Place, is_named: bool, is_reading: bool) -> Result<()> {
        let Some(track) = self.library.track(place.entry)? else { return Ok(()) };
        if self.plays(&track) {
            return Ok(());
        }
        let read = Progress::Read { entry: place.entry, offset: place.offset, text: place.text.clone() };
        if is_reading && self.is_awaited(&track) && track.text == place.text {
            // The audio starts here, also when it has come and the player was not told yet.
            self.note(&[read])?;
            self.remember(true, true)?;
            if let Some(held) = &mut self.machine.held {
                held.start = SAVED;
            }
            self.note_used()?;
            return self.catch_up(&track);
        }
        self.catch_up(&track)?;
        if self.plays(&track) {
            return Ok(());
        }
        if track.text != place.text {
            // The text is another one since. The library knows where the place went, and the player gets it from there.
            return if is_reading { self.note(&[read]).map(drop) } else { Ok(()) };
        }
        let leads = self.leads(&track);
        if leads {
            // The user takes over from the system, as with a button.
            self.machine.is_interrupted = false;
        }
        let moved = leads && self.move_sound_to(&track, place.offset, is_named, false)?;
        if moved {
            self.forget_moves();
        }
        let held = self.machine.held.as_mut().filter(|held| leads && held.track.id == track.id && held.sound.is_some());
        let mut may_move = false;
        if let Some(Start::Saved { over, .. }) = held.map(|held| &mut held.start)
            && let Some(seconds) = track.resume_time(place.offset)
        {
            // It is not loaded. Should it have been heard to its end, it starts here.
            (*over, may_move) = (Some(seconds), true);
        }
        if !is_reading {
            if moved || may_move {
                self.wait_to_note();
            }
            return Ok(());
        }
        if leads {
            self.note_used()?;
        }
        let held = self.machine.held.as_mut().filter(|held| leads && held.track.id == track.id);
        if let Some(held) = held {
            if held.sound.is_some() {
                if track.is_untimed(place.offset) {
                    return self.save_in_rest(place.offset);
                }
                // One place: that of the audio is the one in the text. A place that came meanwhile is the earlier one.
                let arrived = self.library.whereabouts(track.id)?.is_some_and(|at| at != held.known);
                if moved || arrived || held.is_opened {
                    return self.save(true, Some(true));
                }
                let Place { entry, offset, text } = held.place();
                self.note(&[Progress::CameTo { entry, offset, text }])?;
                return self.remember(false, true);
            }
            held.start = SAVED;
            self.note(&[read])?;
            return self.remember(true, true);
        }
        self.note(&[read])?;
        if let Some(held) = self.machine.held.as_mut().filter(|held| held.track.id == track.id) {
            // It failed, and Play begins here.
            held.seconds = track.resume_time(place.offset).unwrap_or(0.0);
            self.remember(true, true)?;
        } else if self.machine.held.as_ref().is_some_and(|held| held.is_in_text_of(&track)) {
            // Another chapter waits for its audio. The place of the book is from here.
            self.remember(false, true)?;
        }
        Ok(())
    }

    /// Whether reading in this text moves the audio: in the paused one, in the chapter that is waited for, and in one that was only opened, where nothing but
    /// files is loaded. Reading another text leaves the player alone.
    fn leads(&self, track: &Track) -> bool {
        let Some(held) = &self.machine.held else { return track.file().is_some() };
        if self.is_awaited(track) {
            return true;
        }
        if held.wants || held.track.id == track.id && matches!(held.phase, Phase::Failed(_)) {
            // What failed stays a failure until Play.
            return false;
        }
        if held.has_played { held.is_in_text_of(track) } else { track.file().is_some() }
    }

    fn tap(&mut self, id: ReaderId, place: &Place) -> Result<()> {
        let Some(track) = self.library.track(place.entry)?.filter(|track| track.text == place.text) else {
            return Ok(());
        };
        self.machine.is_interrupted = false;
        self.catch_up(&track)?;
        if track.file().is_some() {
            let is_on = |word: &&koro_library::TimedWord| (word.start_offset..word.end_offset).contains(&place.offset);
            let Some(word) = track.words.iter().find(is_on) else { return Ok(()) };
            let held = self.machine.held.as_ref();
            if held.is_some_and(|held| held.track.id == track.id && held.sound.is_some()) {
                self.move_sound(word.start);
            } else {
                self.load(track.id, Some(word.start), false)?;
            }
            self.wait_to_note();
        } else if self.machine.held.as_ref().is_some_and(|held| held.track.id == track.id && held.speech().is_some()) {
            self.go_to_word(place.offset)?;
            self.wait_to_note();
        } else {
            if self.machine.held.as_ref().is_none_or(|held| held.track.id != track.id) {
                self.load(track.id, None, false)?;
            }
            let read = Progress::Read { entry: place.entry, offset: place.offset, text: place.text.clone() };
            self.note(&[read])?;
            self.remember(true, true)?;
            if let Some(held) = &mut self.machine.held {
                held.start = Start::Tapped(place.offset);
            }
        }
        if let Some(reader) = self.machine.reader(id) {
            reader.place = place.clone();
            reader.at = Some(place.entry);
        }
        let was_playing = self.machine.held.as_ref().is_some_and(|held| held.wants);
        self.start()?;
        if was_playing {
            self.save(true, None)?;
        }
        self.follow(Source::Reader(id), true);
        Ok(())
    }

    /// Works out where the audio of the place would start that the reader shows.
    pub(super) fn rest_reader(&mut self, id: ReaderId, is_saved: bool) -> Result<()> {
        let Some(reader) = self.machine.reader(id) else { return Ok(()) };
        let Some(track) = self.library.track(reader.place.entry)? else { return Ok(()) };
        let is_at_place = track.at.place.is_some_and(|(offset, _)| offset == reader.place.offset);
        reader.rest(&track, track.start.filter(|_| is_saved || is_at_place));
        Ok(())
    }
}
