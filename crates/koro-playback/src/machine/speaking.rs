//! Speech: when a text is spoken, from where, and when more of it is made.

use std::sync::Arc;

use koro_library::{Progress, Result, Speech, Track};

use super::{FailedFor, Held, Machine, Phase, Preparation, SAVED, Sound, Start, Turn};
use crate::sentences::{units, word_at};
use crate::speech::{Spoken, estimate};
use crate::{Action, Command, Place, Source, Target};

impl Machine {
    pub(super) fn voice_of(&self, track: &Track) -> Speech {
        let app = || self.voice.clone().unwrap_or(Speech { voice: "phonon:Teddy".into(), speed: 1.0 });
        track.speech.clone().unwrap_or_else(app)
    }

    /// Whether the text is spoken when it is played, and there is a model for its voice.
    pub(super) fn can_speak(&self, track: &Track) -> bool {
        track.is_spoken() && self.has_engine(&self.voice_of(track))
    }

    /// In the sound, or on a pause in the text that is spoken next.
    pub(super) fn can_skip(&self, held: &Held) -> bool {
        held.sound.is_some() || held.phase == Phase::Waiting && self.can_speak(&held.track)
    }

    fn has_engine(&self, speech: &Speech) -> bool {
        self.engines.iter().any(|engine| speech.voice.split(':').next() == Some(engine))
    }
}

impl Turn<'_> {
    /// Speaks what the user waits for, once that is possible.
    pub(super) fn speak_if_wanted(&mut self) -> Result<()> {
        if self.speak_from_rest()? { self.awaited_came() } else { Ok(()) }
    }

    /// Speaks the held text from where the user is in it. Says whether it did: they want it, and nothing sounds yet.
    pub(super) fn speak_from_rest(&mut self) -> Result<bool> {
        let Some(held) = &self.machine.held else { return Ok(false) };
        if !(held.wants && held.phase == Phase::Waiting && self.machine.can_speak(&held.track)) {
            return Ok(false);
        }
        // A reader can have put it at the saved place too.
        let saved = held.track.at.place.map(|(offset, _)| offset);
        let is_saved = match held.start {
            Start::Opened(offset) => Some(offset) == saved,
            Start::Tapped(_) => false,
            _ => true,
        };
        self.speak(held.waiting_offset(), is_saved)
    }

    /// Speaks the held text from the word at `offset`. False without a model for the voice, and when the library has another
    /// text already, which the player is told of next.
    ///
    /// The end of a text is saved as its last character. If the place `is_saved`, that was heard, and it starts over.
    fn speak(&mut self, offset: u32, is_saved: bool) -> Result<bool> {
        let rate = self.machine.rate();
        let Some(held) = &self.machine.held else { return Ok(false) };
        let (entry, identity) = (held.track.id, held.track.text.clone());
        let offset = if offset >= held.track.text_length { 0 } else { offset };
        let voice = self.machine.voice_of(&held.track);
        if !self.machine.has_engine(&voice) {
            return Ok(false);
        }
        let prepared = self.machine.prepared.next.as_ref().filter(|next| !next.has_failed && offset == 0);
        let prepared = prepared.and_then(|next| next.speech.clone());
        let is_it =
            |spoken: &Arc<Spoken>| (spoken.entry, &spoken.identity, &spoken.speech) == (entry, &identity, &voice);
        let spoken = match prepared.filter(is_it) {
            Some(spoken) => {
                self.machine.prepared = Preparation::default();
                spoken
            }
            None => {
                self.drop_prepared();
                let text = self.library.text(entry)?;
                let Some(text) = text.filter(|text| text.0 == identity) else { return Ok(false) };
                let is_over = is_saved
                    && text.1.char_indices().next_back().is_some_and(|(last, _)| offset >= units(&text.1[..last]));
                Arc::new(Spoken::new(entry, text, voice, if is_over { 0 } else { offset }, rate))
            }
        };
        let number = self.command(Action::Speak { rate, plays: true });
        let Some(held) = &mut self.machine.held else { return Ok(false) };
        (held.phase, held.seconds) = (Phase::Loading, spoken.buffer().position());
        held.is_at_start = false;
        if !matches!(held.start, Start::Opened(_)) {
            held.start = Start::Here;
        }
        held.sound = Some(Sound::new(number, Some(spoken)));
        held.noted_offset = held.offset();
        let wants = held.wants;
        if wants && self.machine.activation.is_none() {
            self.activate();
        }
        Ok(true)
    }

    /// Goes to the word at `offset` of what is spoken. Where there is no sound of it, it is spoken anew, on a pause not before
    /// Play.
    pub(super) fn go_to_word(&mut self, offset: u32) -> Result<()> {
        let Some(held) = &self.machine.held else { return Ok(()) };
        let Some(speech) = held.speech() else { return Ok(()) };
        let word = speech.word_start(offset);
        let (is_awaited, start) = {
            let buffer = speech.buffer();
            (buffer.is_awaited(), buffer.start_of(word))
        };
        if is_awaited && word == held.offset() {
            // It is on its way.
            return Ok(());
        }
        if let Some(start) = start {
            self.seek_sound(start);
        } else if !(held.wants && self.speak(word, false)?) {
            self.rest_speech(Some(word));
        }
        Ok(())
    }

    /// Nothing is spoken any more, and the player stays in the text: at `offset`, or where the library says.
    pub(super) fn rest_speech(&mut self, offset: Option<u32>) {
        self.drop_prepared();
        self.command(Action::Unload);
        self.deactivate();
        if let Some(held) = &mut self.machine.held {
            (held.sound, held.phase, held.seconds) = (None, Phase::Waiting, 0.0);
            held.start = offset.map_or(SAVED, Start::Opened);
        }
    }

    /// Back or on by so many seconds of the sound.
    pub(super) fn skip(&mut self, from: Source, seconds: f64) -> Result<()> {
        let Some(held) = self.machine.held.as_ref().filter(|_| seconds.is_finite()) else { return Ok(()) };
        let offset = held.offset();
        if let Some(speech) = held.speech() {
            let now = speech.buffer().position();
            // Before the first sound there is only the text, if it was not begun at its start.
            let to = if speech.is_from_start() { (now + seconds).max(0.0) } else { now + seconds };
            let there = Some(to).filter(|to| *to >= 0.0 && speech.buffer().move_to(*to));
            let guess = speech.buffer().estimate(offset, seconds, speech.speech.speed);
            match there {
                Some(to) => self.seek_sound(to),
                None => self.go_to_word(guess)?,
            }
            return self.moved_by(from);
        }
        if held.phase == Phase::Waiting && self.machine.can_speak(&held.track) {
            let entry = held.track.id;
            let Some((text, whole)) = self.library.text(entry)? else { return Ok(()) };
            if held.track.text != text {
                // Its places are those of another text. What comes of that is told soon, or can be a file.
                if let Some(track) = self.library.track(entry)? {
                    self.catch_up(&track)?;
                }
                let is_there = |held: &&Held| held.track.text == text && held.phase == Phase::Waiting;
                if self.machine.held.as_ref().filter(is_there).is_none() {
                    return Ok(());
                }
            }
            let Some(held) = &self.machine.held else { return Ok(()) };
            let speed = self.machine.voice_of(&held.track).speed;
            let guess = estimate(held.offset(), seconds, speed, held.track.text_length);
            let offset = word_at(&whole, guess).0;
            return self.seek(from, Target::Offset { offset, text });
        }
        let start = held.start;
        self.seek(from, Target::Seconds(held.seconds + seconds))?;
        if let Start::Saved { at, over } = start
            && let Some(held) = self.machine.held.as_mut().filter(|held| held.has_file())
        {
            // It is not loaded, so what was the saved place can still be the end.
            held.start = Start::Saved { at, over: Some((over.unwrap_or(0.0) + seconds).max(0.0)) };
        }
        Ok(())
    }

    /// The app has another voice, or another model came or went.
    pub(super) fn voice_changed(&mut self) -> Result<()> {
        if let Some(held) = self.machine.held.as_ref().filter(|held| held.speech().is_some()) {
            self.speech_changed(held.track.clone())?;
        }
        self.check_prepared()?;
        self.speak_if_wanted()
    }

    /// The text that is spoken, or its voice, can be another one. It goes on at the word that is heard, or where the library
    /// says that this place went.
    pub(super) fn speech_changed(&mut self, new: Track) -> Result<()> {
        let Some(held) = &self.machine.held else { return Ok(()) };
        let Some(speech) = held.speech() else { return Ok(()) };
        let is_other_text = new.text != speech.identity;
        // Without its model no more of it can be made.
        let is_other_voice = self.machine.voice_of(&new) != speech.speech || !self.machine.has_engine(&speech.speech);
        let (wants, is_opened) = (held.wants, held.is_opened);
        let Place { entry, mut offset, text } = held.place();
        if (is_other_text || is_other_voice) && wants && (held.has_moved() || held.known != new.at) {
            self.note(&[Progress::Read { entry, offset, text }])?;
            self.is_noted();
        }
        if let Some(held) = &mut self.machine.held {
            held.track = new;
        }
        if wants && (is_other_text || is_other_voice) {
            self.remember(true, true)?;
        }
        if !is_other_text && !is_other_voice {
            return Ok(());
        }
        if !wants {
            // One that was only opened is known to nobody else.
            self.rest_speech((is_opened && !is_other_text).then_some(offset));
            return Ok(());
        }
        if is_other_text {
            offset = self.machine.held.as_ref().map_or(0, |held| held.waiting_offset());
        }
        if !self.speak(offset, false)? {
            self.rest_speech(None);
        }
        Ok(())
    }

    // Making it.

    /// The call that makes speech has returned.
    pub(super) fn made(&mut self, number: u64, has_failed: bool) -> Result<()> {
        let is_made = |speech: &Arc<Spoken>| speech.buffer().finish(number).map(|has_more| has_more && !has_failed);
        if let Some(next) = &mut self.machine.prepared.next
            && let Some(is_made) = next.speech.as_ref().and_then(is_made)
        {
            next.has_failed = !is_made;
            return Ok(());
        }
        let speech = self.machine.held.as_ref().and_then(|held| held.speech());
        if speech.and_then(is_made) == Some(false) {
            self.save(false, None)?;
            self.fail(FailedFor::Unplayable);
        }
        Ok(())
    }

    /// Tells the engine and the player what is spoken now, and asks for more where little is left. A chapter that is prepared
    /// comes after the one that is heard.
    pub(super) fn make(&mut self) -> Option<Command> {
        let rate = self.machine.rate();
        let held = self.machine.held.as_ref();
        let heard = held.and_then(|held| held.sound.as_ref());
        let heard = heard.and_then(|sound| Some((sound.number, sound.speech.clone()?)));
        let next = self.machine.prepared.next.as_ref().filter(|next| !next.has_failed);
        let next = next.and_then(|next| Some((0, next.speech.clone()?)));
        let wants = held.is_some_and(|held| held.wants);
        if let Some((_, speech)) = heard.as_ref().filter(|_| !wants) {
            speech.buffer().stop();
        }
        let all: Vec<_> = heard.into_iter().chain(next).collect();
        for (_, speech) in &all {
            speech.buffer().set_rate(rate);
        }
        self.machine.speeches.set(all.clone());
        if all.iter().any(|(_, speech)| speech.buffer().is_being_made()) {
            return None;
        }
        let (_, speech) = all.iter().find(|(_, speech)| wants && speech.buffer().needs_more())?;
        self.machine.number += 1;
        speech.buffer().begin(self.machine.number);
        Some(Command { number: self.machine.number, action: Action::Make })
    }
}
