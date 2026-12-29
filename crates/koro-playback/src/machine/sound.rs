//! The sound: what the player is given, what it tells, and the next chapter, ready before this one ends.

use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::Arc;

use koro_library::{Progress, Result, Track, Uuid};

use super::{FailedFor, Held, Moving, Phase, Preparation, Prepared, SAVED, Sound, Start, Turn, Upcoming, waits};
use crate::next::{Direction, next};
use crate::speech::Spoken;
use crate::{Action, Report, Source};

/// While it plays, the place is noted this often, in milliseconds.
const NOTE_EVERY: u64 = 15_000;
/// A seek whose end was not told counts as done after this long, in milliseconds.
const SEEK_LASTS: u64 = 2_000;
/// The next chapter is prepared this many seconds of listening before the end.
const PREPARE_BEFORE: f64 = 30.0;
/// So close to the end a saved place means that the entry starts over.
const END: f64 = 0.5;

impl Turn<'_> {
    /// Gives the player the entry, at `at` or where the user was. The one it has goes on playing or resting. Another one is
    /// paused, unless `keeps` says that playing goes over to it.
    pub(super) fn load(&mut self, id: Uuid, at: Option<f64>, keeps: bool) -> Result<()> {
        let is_other = self.machine.held.as_ref().is_none_or(|held| held.track.id != id);
        if is_other {
            self.machine.question = None;
            self.save(false, None)?;
            if !keeps {
                self.pause()?;
            }
        }
        // After that: the place that was just noted can be in it.
        let Some(track) = self.library.track(id)? else {
            return if is_other { Ok(()) } else { self.entry_is_gone() };
        };
        let old = self.machine.held.take();
        if let Some(old) = old.as_ref().filter(|_| is_other) {
            self.leave_readers(old, Some(&track));
        }
        let had_sound = old.as_ref().is_some_and(|old| old.sound.is_some());
        let is_last = !is_other && old.as_ref().is_some_and(|old| old.is_last);
        let (wants, has_played) = old.map_or((false, false), |old| (old.wants, old.has_played && !is_other));
        let saved = track.start.unwrap_or(0.0);
        let seconds = at.unwrap_or(saved).max(0.0);
        let file = track.file().cloned();
        let mut held = Held {
            phase: Phase::Loading,
            sound: None,
            wants,
            has_played,
            seconds,
            noted_seconds: saved,
            noted_offset: 0,
            is_opened: false,
            is_last,
            start: if at.is_none() { Start::Saved { at: saved, over: None } } else { Start::Here },
            is_at_start: !wants && seconds == 0.0,
            known: track.at.clone(),
            noted_at: self.now,
            track,
        };
        let Some(file) = file else {
            let waits = waits(&held.track);
            held.phase = Phase::Waiting;
            self.machine.held = Some(held);
            let speaks = self.speak_from_rest();
            if speaks.is_err() && had_sound {
                // The player still has the sound before it, which is not held any more.
                self.command(Action::Unload);
            }
            if speaks? {
                self.machine.moving = None;
                return Ok(());
            }
            self.drop_prepared();
            if !waits {
                self.fail_with_sound(FailedFor::NoAudio, had_sound);
                return Ok(());
            }
            self.machine.moving = None;
            if had_sound {
                self.command(Action::Unload);
            }
            self.deactivate();
            return Ok(());
        };
        let prepared = self.take_prepared(id, &file, wants);
        let action = Action::Load { file, start: seconds, rate: self.machine.rate(), plays: wants, prepared };
        let number = self.command(action);
        held.sound = Some(Sound::new(number, None));
        self.machine.held = Some(held);
        if wants && self.machine.activation.is_none() {
            self.activate();
        }
        Ok(())
    }

    pub(super) fn seek_sound(&mut self, seconds: f64) {
        let Some(wants) = self.machine.held.as_ref().map(|held| held.wants) else { return };
        let number = self.command(Action::Seek { seconds, plays: wants });
        let until = self.now + SEEK_LASTS;
        let Some(held) = &mut self.machine.held else { return };
        let Some(sound) = &mut held.sound else { return };
        (sound.seek, sound.is_dry) = (Some((number, until)), false);
        held.seconds = seconds;
        if let Some(speech) = &sound.speech {
            speech.buffer().move_to(seconds);
        }
        // Moving in an entry that ended does not make it unfinished: the player is only somewhere else.
        held.phase = if sound.is_loaded { Phase::Ready } else { Phase::Loading };
        if held.start == Start::Finished {
            held.start = Start::Here;
        }
    }

    /// The user moves the sound.
    pub(super) fn move_sound(&mut self, seconds: f64) {
        let Some(held) = &mut self.machine.held else { return };
        let end = held.sound.as_ref().and_then(|sound| sound.duration).unwrap_or(f64::INFINITY);
        (held.start, held.is_at_start) = (Start::Here, false);
        self.seek_sound(seconds.min(end).max(0.0));
    }

    /// Puts the paused player at `offset` of the text, and loads it if needed. At the word it is at already, its exact
    /// seconds stay. `is_named`: the user chose the place, and the start of a chapter is then the start of its audio.
    /// `is_saved`: it is the place the library has, maybe with its exact seconds. Says whether the sound moved.
    pub(super) fn move_sound_to(&mut self, track: &Track, offset: u32, is_named: bool, is_saved: bool) -> Result<bool> {
        let held = self.machine.held.as_ref().filter(|held| held.track.id == track.id);
        let has_played = self.machine.held.as_ref().is_some_and(|held| held.has_played);
        if let Some(held) = held
            && let Some(speech) = held.speech()
        {
            if speech.word_start(offset) == held.offset() && held.phase != Phase::Finished {
                return Ok(false);
            }
            self.go_to_word(offset)?;
            return Ok(true);
        }
        if let Some(held) = held.filter(|held| held.sound.is_some()) {
            if is_named && offset == 0 && track.in_book {
                self.move_sound(0.0);
                return Ok(true);
            }
            if is_saved && matches!(held.start, Start::Over { .. }) {
                return Ok(false);
            }
            // At the end no word is spoken any more, also not the last one.
            let is_over = held.phase == Phase::Finished || held.offset() >= track.text_length;
            // Words can stop before the text does. In the sound after them the last one is long over, though none has followed.
            let is_in_rest = track.is_after_words(held.seconds);
            let is_same_word = !is_over
                && track.time_of(offset) == track.time_of(held.offset())
                && (!is_in_rest || track.is_untimed(offset));
            let exact = track.start.filter(|_| is_saved && is_in_rest);
            if exact == Some(held.seconds) {
                return Ok(false);
            }
            let seconds = exact.or_else(|| track.resume_time(offset)).filter(|_| !is_same_word);
            let Some(seconds) = seconds else { return Ok(false) };
            self.move_sound(seconds);
            return Ok(true);
        }
        let is_waiting = held.is_some_and(|held| held.phase == Phase::Waiting);
        if track.file().is_some() {
            let at = track.resume_time(offset).unwrap_or(0.0);
            self.load(track.id, if is_saved { None } else { Some(at) }, false)?;
        } else {
            if !is_waiting {
                self.load(track.id, Some(0.0), false)?;
            }
            if let Some(held) = self.machine.held.as_mut().filter(|held| held.track.id == track.id) {
                held.start = if is_saved { SAVED } else { Start::Opened(offset) };
            }
        }
        if has_played {
            self.has_played();
        }
        Ok(true)
    }

    pub(super) fn report(&mut self, number: u64, report: Report) -> Result<()> {
        match report {
            Report::Activated => return Ok(()),
            Report::ActivationFailed => {
                // One for an earlier start stops nothing.
                if self.machine.activation == Some(number) {
                    self.machine.activation = None;
                    self.pause()?;
                }
                return Ok(());
            }
            Report::Prepared => return Ok(()),
            Report::PrepareFailed => {
                if let Some(next) = self.machine.prepared.next.as_mut().filter(|next| next.number == number) {
                    next.has_failed = true;
                }
                return Ok(());
            }
            Report::Sought => {
                let sound = self.machine.held.as_mut().and_then(|held| held.sound.as_mut());
                if let Some(sound) = sound
                    && sound.seek.take_if(|(seek, _)| *seek == number).is_some()
                {
                    sound.is_unsure = false;
                }
                return Ok(());
            }
            Report::Made => return self.made(number, false),
            Report::MakeFailed => return self.made(number, true),
            Report::Loaded(_) | Report::Failed | Report::Time(_) | Report::RanDry | Report::Ended => {}
        }
        let rate = self.machine.rate();
        let Some(held) = &mut self.machine.held else { return Ok(()) };
        let Some(sound) = held.sound.as_mut().filter(|sound| sound.number == number) else { return Ok(()) };
        // From before it or not, the end is where a seek to the end leads. It is told once, and maybe before `Sought`.
        // Also just short of it: to lose the last half second is better than to wait for an end that was told already.
        let is_end = sound.end().is_some_and(|end| held.seconds >= end - END);
        if report == Report::Ended && held.wants && is_end {
            sound.seek = None;
        }
        // What else is told while a seek is open can be from before it.
        if sound.seek.take_if(|(_, until)| self.now >= *until).is_some() {
            sound.is_unsure = true;
        }
        let is_seeking = sound.seek.is_some();
        match report {
            Report::Loaded(duration) if !sound.is_loaded => {
                sound.is_loaded = true;
                sound.duration = duration.filter(|duration| duration.is_finite() && *duration > 0.0);
                held.phase = if held.start == Start::Finished { Phase::Finished } else { Phase::Ready };
                if let Some(speech) = &sound.speech {
                    // It is known now when the word is spoken that it starts at.
                    held.seconds = speech.buffer().position();
                }
                self.machine.moving = None;
                self.correct_start()
            }
            Report::Failed if !sound.is_loaded => self.load_failed(),
            Report::Failed => {
                self.save(false, None)?;
                self.fail(FailedFor::Unplayable);
                Ok(())
            }
            Report::Time(_) | Report::RanDry | Report::Ended if is_seeking => Ok(()),
            Report::RanDry if held.wants && held.phase == Phase::Ready => {
                if let Some(speech) = &sound.speech {
                    speech.buffer().run_dry();
                    sound.is_dry = true;
                }
                Ok(())
            }
            // Only a seek goes back. Else it is a late one, or the player rounds.
            Report::Time(seconds) if !sound.is_unsure && seconds < held.seconds => Ok(()),
            Report::Time(seconds) if held.wants && held.phase == Phase::Ready && seconds.is_finite() => {
                let seconds = seconds.max(0.0);
                let mut left = sound.duration.map(|duration| (duration - seconds) / rate);
                if let Some(speech) = &sound.speech {
                    let mut buffer = speech.buffer();
                    if !buffer.move_to(seconds) {
                        // There is no such sound.
                        return Ok(());
                    }
                    left = buffer.left();
                }
                sound.is_dry = false;
                (held.seconds, held.is_at_start) = (seconds, false);
                let is_due = self.now >= held.noted_at + NOTE_EVERY;
                if let Some(left) = left {
                    self.prepare_next(left)?;
                }
                if is_due {
                    self.is_due = true;
                    self.save(false, None)?;
                    if let Some(held) = &mut self.machine.held {
                        held.noted_at = self.now;
                    }
                }
                Ok(())
            }
            Report::Ended if held.phase == Phase::Ready && (sound.speech.is_none() || sound.end().is_some()) => {
                self.ended(number)
            }
            _ => Ok(()),
        }
    }

    /// The place it was loaded at was chosen before anybody knew where the audio ends.
    fn correct_start(&mut self) -> Result<()> {
        let Some(held) = &mut self.machine.held else { return Ok(()) };
        let start = held.start;
        if let Start::Saved { .. } = start {
            held.start = Start::Here;
        }
        let Some(duration) = held.sound.as_ref().and_then(|sound| sound.duration) else { return Ok(()) };
        if let Start::Saved { at, over } = start
            && is_end(at, duration)
        {
            // It was heard to its end, so it starts over. That is no move to note before it plays, unless the user moved it.
            let has_moved = over.is_some();
            let over = over.unwrap_or(0.0).min(duration);
            let rest = held.track.at.place.map(|(offset, _)| offset).filter(|offset| held.track.is_untimed(*offset));
            let has_played = held.has_played;
            held.is_at_start = !held.wants && over == 0.0;
            if !held.wants && !has_moved {
                (held.start, held.noted_seconds) = (Start::Over { at }, over);
            }
            self.seek_sound(over);
            // A chapter that was opened since is noted with Play.
            if has_moved && self.machine.held.as_ref().is_some_and(|held| !held.is_opened) {
                match rest {
                    Some(offset) => self.save_in_rest(offset)?,
                    None => self.save(true, Some(has_played))?,
                }
            }
            // The text that goes with it can be where that seemed to be.
            self.go(Source::System);
            return Ok(());
        }
        if let Start::Saved { over: Some(_), .. } = start
            && !held.is_opened
            && let Some(offset) = held.track.at.place.map(|(offset, _)| offset)
            && held.track.is_untimed(offset)
            && held.seconds <= duration
        {
            // The user has read in the rest since, and the sound stays where it is.
            return self.save_in_rest(offset);
        }
        if held.seconds > duration {
            let has_played = held.has_played;
            let was_noted = held.noted_seconds == held.seconds;
            self.seek_sound(duration);
            if let Some(held) = self.machine.held.as_mut().filter(|_| start == Start::Finished) {
                (held.phase, held.start) = (Phase::Finished, start);
            }
            if was_noted {
                // What was noted when the user moved it was beyond the end.
                self.save(true, Some(has_played))?;
            }
        }
        Ok(())
    }

    fn ended(&mut self, number: u64) -> Result<()> {
        let Some(held) = &mut self.machine.held else { return Ok(()) };
        held.seconds = held.sound.as_ref().and_then(Sound::end).unwrap_or(held.seconds);
        if let Some(speech) = held.speech() {
            // The last time that was told is before it.
            speech.buffer().move_to(held.seconds);
        }
        held.is_at_start = false;
        let (id, wanted, seconds) = (held.track.id, held.wants, held.seconds);
        let Some(track) = self.library.track(id)? else { return self.entry_is_gone() };
        self.catch_up(&track)?;
        let sound = self.machine.held.as_ref().and_then(|held| held.sound.as_ref());
        if sound.is_none_or(|sound| sound.number != number) {
            // It was the end of other audio. What is there now goes on at the last word that was heard.
            return Ok(());
        }
        self.save(true, None)?;
        let mut progress = vec![Progress::Finished { entry: id }];
        if wanted && track.in_book && track.is_primary {
            let queue = self.library.queue(track.folder)?;
            // The end of the last chapter is the end of the book, also where the words stop before it.
            if queue.iter().rfind(|item| item.is_primary && item.has_text).is_some_and(|last| last.id == id) {
                progress.push(Progress::CameTo { entry: id, offset: track.text_length, text: track.text });
            }
        }
        self.note(&progress)?;
        self.remember(true, true)?;
        if !track.plays_on {
            return self.finish();
        }
        self.machine.skipped = None;
        let direction = Direction::Forward;
        self.machine.moving = Some(Moving { origin: id, seconds, direction, is_asked: false, tried: HashSet::new() });
        self.advance()
    }

    /// The audio of the entry cannot be played. On the way from one entry to the next a collection passes over it, and says
    /// so. Else, and always in a book, the user sees a failure.
    fn load_failed(&mut self) -> Result<()> {
        let Some(held) = &self.machine.held else { return Ok(()) };
        match &mut self.machine.moving {
            Some(moving) if !held.track.in_book => {
                moving.tried.insert(held.track.id);
                self.machine.skipped = Some(held.track.title.clone());
                self.advance()
            }
            _ => {
                self.fail(FailedFor::Unplayable);
                Ok(())
            }
        }
    }

    pub(super) fn fail(&mut self, reason: FailedFor) {
        let has_sound = self.machine.held.as_ref().is_some_and(|held| held.sound.is_some());
        self.fail_with_sound(reason, has_sound);
    }

    fn fail_with_sound(&mut self, reason: FailedFor, has_sound: bool) {
        self.machine.moving = None;
        self.drop_prepared();
        if has_sound {
            self.command(Action::Unload);
        }
        self.deactivate();
        if let Some(held) = &mut self.machine.held {
            (held.phase, held.sound, held.wants) = (Phase::Failed(reason), None, false);
        }
    }

    /// The user closed the player.
    pub(super) fn close(&mut self) -> Result<()> {
        self.pause()?;
        self.note(&[Progress::Playing { entry: None }])?;
        self.let_go();
        self.open_last_reader()
    }

    /// The player holds nothing any more.
    pub(super) fn let_go(&mut self) {
        // First: the exact seconds go with the sound.
        if let Some(held) = self.machine.held.take() {
            self.leave_readers(&held, None);
            self.machine.held = Some(held);
        }
        self.fail(FailedFor::NoAudio);
        self.machine.held = None;
        (self.machine.question, self.machine.skipped, self.machine.is_interrupted) = (None, None, false);
        self.machine.readers.iter_mut().for_each(|reader| reader.follows = false);
    }

    /// The readers that went with the sound stay where it was, when it goes to a text they do not show.
    fn leave_readers(&mut self, held: &Held, next: Option<&Track>) {
        if next.is_some_and(|next| held.track.id != next.id && held.is_in_text_of(next)) {
            return;
        }
        for reader in self.machine.readers.iter_mut().filter(|reader| reader.follows && reader.shows(held)) {
            reader.place = held.place();
            reader.rest(&held.track, held.has_file().then_some(held.seconds));
        }
    }

    pub(super) fn entry_is_gone(&mut self) -> Result<()> {
        self.let_go();
        Ok(())
    }

    // The next chapter, ready before this one ends.

    fn prepare_next(&mut self, left: f64) -> Result<()> {
        if left > PREPARE_BEFORE {
            // The user went back.
            self.drop_prepared();
            return Ok(());
        }
        if self.machine.prepared.is_checked || left <= 0.0 {
            return Ok(());
        }
        self.machine.prepared.is_checked = true;
        if let Some((entry, sound)) = self.wanted_next()? {
            let (number, speech) = match &sound {
                Upcoming::File(file) => (self.command(Action::Prepare { file: file.clone() }), None),
                Upcoming::Speech(voice, _) => {
                    let Some(text) = self.library.text(entry)? else { return Ok(()) };
                    (0, Some(Arc::new(Spoken::new(entry, text, voice.clone(), 0, self.machine.rate()))))
                }
            };
            self.machine.prepared.next = Some(Prepared { number, entry, sound, speech, has_failed: false });
        }
        Ok(())
    }

    /// The chapter that would play after this one, and its sound.
    pub(super) fn wanted_next(&self) -> Result<Option<(Uuid, Upcoming)>> {
        let Some(held) = self.machine.held.as_ref().filter(|held| held.track.in_book && held.track.plays_on) else {
            return Ok(None);
        };
        let queue = self.library.queue(held.track.folder)?;
        let Some(next) = next(&queue, held.track.id, Direction::Forward, true, &HashSet::new()) else {
            return Ok(None);
        };
        if let Some(file) = &next.file {
            return Ok(Some((next.id, Upcoming::File(file.clone()))));
        }
        let track = self.library.track(next.id)?.filter(|track| self.machine.can_speak(track));
        Ok(track.map(|track| (next.id, Upcoming::Speech(self.machine.voice_of(&track), track.text))))
    }

    /// The number of the chapter that was prepared, if it is this one.
    fn take_prepared(&mut self, entry: Uuid, file: &PathBuf, wants: bool) -> Option<u64> {
        let next = self.machine.prepared.next.as_ref()?;
        let is_it = matches!(&next.sound, Upcoming::File(prepared) if prepared == file);
        if wants && next.entry == entry && is_it && !next.has_failed {
            let number = next.number;
            self.machine.prepared = Preparation::default();
            return Some(number);
        }
        self.drop_prepared();
        None
    }

    pub(super) fn drop_prepared(&mut self) {
        let dropped = std::mem::take(&mut self.machine.prepared).next;
        if dropped.is_some_and(|next| next.speech.is_none()) {
            self.command(Action::DropPrepared);
        }
    }
}

/// Whether nothing is left to hear after the saved seconds.
pub(super) fn is_end(saved: f64, duration: f64) -> bool {
    saved > 0.0 && saved >= duration - END
}

impl Sound {
    pub(super) fn new(number: u64, speech: Option<Arc<Spoken>>) -> Self {
        Self { number, is_loaded: false, duration: None, seek: None, is_unsure: false, speech, is_dry: false }
    }

    /// Where it ends, once that is known.
    fn end(&self) -> Option<f64> {
        self.duration.or_else(|| self.speech.as_ref()?.buffer().end())
    }
}
