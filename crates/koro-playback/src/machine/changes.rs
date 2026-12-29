//! What changed in the library, here or by another device.

use koro_library::{AudioSource, Changes, Progress, Result, Track, TrackAudio, Uuid};

use super::sound::is_end;
use super::{Held, Phase, ROUNDING, SAVED, Start, Turn};
use crate::shown::Go;
use crate::{Place, Source};

impl Turn<'_> {
    pub(super) fn library_changed(&mut self, changes: &Changes) -> Result<()> {
        self.machine.around = None;
        self.held_changed()?;
        let is_touched = |entry: &Uuid| changes.entries.contains(entry) || changes.places.contains(entry);
        for index in 0..self.machine.readers.len() {
            if is_touched(&self.machine.readers[index].place.entry) {
                self.take_arrived_reading(index)?;
            }
        }
        let readers = self.machine.readers.iter().filter(|reader| is_touched(&reader.place.entry));
        for (id, entry, was_moved) in
            readers.map(|reader| (reader.id, reader.place.entry, reader.moved.is_some())).collect::<Vec<_>>()
        {
            if !was_moved {
                self.rest_reader(id, false)?;
            } else if let Some(track) = self.library.track(entry)?
                && let Some(reader) = self.machine.reader(id)
            {
                reader.refresh(&track);
            }
        }
        if self.machine.held.is_none() {
            // The audio of an open text may have come.
            self.open_last_reader()?;
        }
        self.check_prepared()
    }

    /// What was prepared goes when something else would play next.
    pub(super) fn check_prepared(&mut self) -> Result<()> {
        let wanted = if self.machine.prepared.is_checked { self.wanted_next()? } else { None };
        if self.machine.prepared.next.as_ref().map(|next| (next.entry, next.sound.clone())) != wanted {
            self.drop_prepared();
        }
        Ok(())
    }

    /// The library can have other audio or another text of the held entry before the player is told. The words of the one mean
    /// nothing in the other, so the player gets it first.
    pub(super) fn catch_up(&mut self, track: &Track) -> Result<()> {
        let is_behind = self.machine.held.as_ref().is_some_and(|Held { track: held, .. }| {
            held.id == track.id
                && (&held.audio, &held.audio_hash, &held.text) != (&track.audio, &track.audio_hash, &track.text)
        });
        if is_behind { self.held_changed() } else { Ok(()) }
    }

    fn held_changed(&mut self) -> Result<()> {
        let Some(held) = &mut self.machine.held else { return Ok(()) };
        let Some(new) = self.library.track(held.track.id)? else { return self.entry_is_gone() };
        held.keep_start(&new);
        let known_book = held.known.book;
        let has_file = new.file().is_some();
        if held.speech().is_some() && !has_file && new.audio_source == AudioSource::Speech {
            // Also when it is known that another device has audio: what is spoken goes on.
            self.speech_changed(new)?;
        } else if held.speech().is_some()
            || (&held.track.audio, &held.track.audio_hash) != (&new.audio, &new.audio_hash)
        {
            self.audio_changed(new)?;
            // Loading takes the place of the book for known. One that came with the audio is still to be taken.
            if let Some(held) = self.machine.held.as_mut().filter(|held| !held.wants) {
                held.known.book = known_book;
            }
        } else {
            held.take_track(new);
        }
        self.take_arrived_place()?;
        self.take_arrived_book_place()?;
        self.speak_if_wanted()
    }

    fn audio_changed(&mut self, new: Track) -> Result<()> {
        let Some(held) = &self.machine.held else { return Ok(()) };
        let id = new.id;
        if held.wants && held.sound.is_some() && (held.has_moved() || held.known != new.at) {
            // What was heard of the old audio since the last note is a place in the text. It is also later than one that
            // came from another device with the new audio.
            let Place { entry, offset, text } = held.place();
            self.note(&[Progress::Read { entry, offset, text }])?;
        }
        let Some(held) = &mut self.machine.held else { return Ok(()) };
        if new.file().is_some() {
            let was_waiting = held.phase == Phase::Waiting;
            let was_tapped = self.machine.held.as_ref().is_some_and(|held| matches!(held.start, Start::Tapped(_)));
            let (at, is_noted) = self.load_awaited(&new)?;
            if is_noted {
                return Ok(());
            }
            if at.is_some() && !was_tapped {
                self.wait_to_note();
            }
            return if was_waiting { self.awaited_came() } else { Ok(()) };
        }
        if held.phase == Phase::Waiting {
            // It has no audio to lose.
            held.take_track(new);
            return Ok(());
        }
        if new.audio == TrackAudio::None {
            // An edit or the user took it. It is not spoken before they ask.
            if !held.has_played {
                self.let_go();
                return self.open_last_reader();
            }
            held.wants = false;
        }
        self.load(id, None, false)
    }

    /// A place in the entry that came from another device moves the paused player. A playing one goes on, and its next note
    /// is the later one.
    pub(super) fn take_arrived_place(&mut self) -> Result<()> {
        let Some(held) = self.machine.held.as_mut().filter(|held| !held.wants) else { return Ok(()) };
        let at = held.track.at.clone();
        if (&held.known.place, &held.known.listened_at) == (&at.place, &at.listened_at) {
            return Ok(());
        }
        let is_new_place = held.known.place != at.place;
        (held.known.place, held.known.listened_at) = (at.place, at.listened_at);
        if held.phase == Phase::Waiting && is_new_place && at.place.is_some() {
            held.start = SAVED;
            self.follow_arrival();
        } else if held.speech().is_some() {
            if is_new_place && at.place.is_some_and(|(offset, _)| offset != held.offset()) {
                self.rest_speech(None);
                self.follow_arrival();
            }
        } else if held.sound.is_some() {
            let at = held.track.start.unwrap_or(0.0);
            let is_loaded = held.phase != Phase::Loading;
            // It was heard to its end there, so it starts over.
            let is_over = held.sound.as_ref().and_then(|sound| sound.duration).is_some_and(|length| is_end(at, length));
            let seconds = if is_over { 0.0 } else { at };
            let moves = (seconds - held.seconds).abs() > ROUNDING;
            // After the last word the text can move while the sound stays.
            let moves_text = is_new_place && held.rest_offset().is_some();
            if moves {
                self.move_sound(seconds);
                self.is_noted();
            }
            if moves || moves_text {
                self.follow_arrival();
            }
            if let Some(held) = self.machine.held.as_mut().filter(|_| is_over || !is_loaded) {
                held.start = if is_over { Start::Over { at } } else { Start::Saved { at, over: None } };
            }
        }
        Ok(())
    }

    /// A place from another device moves an open text whose sound the player does not have. One that plays, or waits to, goes
    /// on, and so does one whose slider the user has moved.
    fn take_arrived_reading(&mut self, index: usize) -> Result<()> {
        let machine = &mut *self.machine;
        let reader = &mut machine.readers[index];
        let Some(track) = self.library.track(reader.place.entry)? else { return Ok(()) };
        let known = std::mem::replace(&mut reader.known, (track.id, track.at.place));
        let has_arrived = known.0 == track.id && known.1 != track.at.place;
        let Some((offset, _)) = track.at.place.filter(|_| has_arrived) else { return Ok(()) };
        let is_led = |held: &Held| {
            held.track.id == track.id
                || held.wants && held.is_in_text_of(&track)
                || reader.follows && reader.shows(held)
        };
        // After a link the app goes back to the place before it.
        if machine.held.as_ref().is_some_and(is_led)
            || reader.is_away
            || reader.moved.is_some()
            || reader.place.text != track.text
            || reader.place.offset == offset
        {
            return Ok(());
        }
        reader.place.offset = offset;
        machine.number += 1;
        reader.go = Some(Go { number: machine.number, place: reader.place.clone() });
        Ok(())
    }

    /// Another place in the book moves the paused player too. It can be in another chapter. The end of a chapter is where listening ended
    /// there, and no place to play from.
    pub(super) fn take_arrived_book_place(&mut self) -> Result<()> {
        let Some(held) = self.machine.held.as_mut().filter(|held| !held.wants && held.has_played) else {
            return Ok(());
        };
        let new = held.track.at.book;
        if held.known.book == new {
            return Ok(());
        }
        let known = std::mem::replace(&mut held.known.book, new).map(|(place, _)| place);
        let id = held.track.id;
        let Some((place, _)) = new.filter(|(place, _)| Some(place) != known.as_ref()) else { return Ok(()) };
        let Some(track) = self.library.track(place.entry)?.filter(|track| place.offset < track.text_length) else {
            return Ok(());
        };
        // The place in the chapter came with it and has the exact seconds.
        let is_at_place = track.at.place.is_some_and(|(offset, _)| offset == place.offset);
        if !self.move_sound_to(&track, place.offset, false, is_at_place)? {
            return Ok(());
        }
        self.is_noted();
        self.forget_moves();
        if track.id != id {
            self.note_opened()?;
        }
        self.follow_arrival();
        Ok(())
    }

    /// The device it came from noted it.
    pub(super) fn is_noted(&mut self) {
        if let Some(held) = &mut self.machine.held {
            (held.noted_seconds, held.is_opened) = (held.seconds, false);
            if held.speech().is_some() {
                held.noted_offset = held.offset();
                held.forget_opened();
            }
        }
    }

    /// The open texts go there too.
    fn follow_arrival(&mut self) {
        self.follow(Source::System, false);
        self.go(Source::System);
    }
}
