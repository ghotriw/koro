//! From one entry to the next.

use std::collections::HashSet;

use koro_library::{Progress, Result, Uuid};

use super::{FailedFor, Moving, Phase, Start, Turn};
use crate::Source;
use crate::next::{Direction, next};
use crate::shown::Question;

/// From this share of a chapter on, leaving it by a button is asked about.
const ASK_FROM: f64 = 0.01;

impl Turn<'_> {
    pub(super) fn neighbour(&self, direction: Direction) -> Result<Option<Uuid>> {
        let Some(held) = &self.machine.held else { return Ok(None) };
        let queue = self.library.queue(held.track.folder)?;
        let none = HashSet::new();
        let tried = self.machine.moving.as_ref().map_or(&none, |moving| &moving.tried);
        Ok(next(&queue, held.track.id, direction, held.track.in_book, tried).map(|item| item.id))
    }

    /// Next or Previous. A book asks first, since the other chapter opens at its beginning.
    pub(super) fn ask_to_move(&mut self, from: Source, direction: Direction) -> Result<()> {
        let Some(held) = &self.machine.held else { return Ok(()) };
        let entry = held.track.id;
        if from != Source::System
            && held.track.in_book
            && held.share() >= ASK_FROM
            && self.neighbour(direction)?.is_some()
        {
            self.machine.question = Some((Question { direction, from }, entry));
            return Ok(());
        }
        self.move_on(from, direction)
    }

    pub(super) fn move_on(&mut self, from: Source, direction: Direction) -> Result<()> {
        // The entry is another one each time, so what could not be played before gets another try.
        if let Some(moving) = &mut self.machine.moving {
            moving.tried.clear();
        }
        let Some(next) = self.neighbour(direction)? else { return Ok(()) };
        let Some(held) = &self.machine.held else { return Ok(()) };
        // Of a move that is still on its way the place it began at is kept.
        let before = self.machine.moving.take().filter(|moving| moving.is_asked);
        let (origin, seconds) = before.map_or((held.track.id, held.seconds), |moving| (moving.origin, moving.seconds));
        self.machine.moving = Some(Moving { origin, seconds, direction, is_asked: true, tried: HashSet::new() });
        self.machine.skipped = None;
        self.begin_chapter(next)?;
        self.load(next, None, true)?;
        self.has_played();
        self.note_opened()?;
        // The user chose it, also on a pause.
        self.note_listening(true)?;
        self.follow(from, true);
        self.go(from);
        Ok(())
    }

    /// A chapter that is reached by a button, or by the sound itself, begins at its start, wherever the user was in it.
    fn begin_chapter(&mut self, id: Uuid) -> Result<()> {
        match self.library.track(id)? {
            Some(track) if track.in_book => {
                self.note(&[Progress::Read { entry: id, offset: 0, text: track.text }]).map(drop)
            }
            _ => Ok(()),
        }
    }

    /// On to what follows the held entry, which ended or could not be played.
    pub(super) fn advance(&mut self) -> Result<()> {
        let Some(moving) = &self.machine.moving else { return self.finish() };
        let (direction, is_asked, origin, seconds) = (moving.direction, moving.is_asked, moving.origin, moving.seconds);
        let from = self.machine.held.as_ref().map(|held| held.track.id);
        if let Some(next) = self.neighbour(direction)? {
            if !is_asked {
                self.begin_chapter(next)?;
            }
            self.load(next, None, true)?;
        } else if from != Some(origin) && self.library.track(origin)?.is_none() {
            // Nothing there can be played, and where it was is gone.
            self.fail(FailedFor::Unplayable);
            return Ok(());
        } else if is_asked {
            // Nothing there can be played: back to where it was, playing or paused as before.
            self.load(origin, Some(seconds), true)?;
            self.machine.moving = None;
        } else if from != Some(origin) {
            // The end of the last one that played.
            if let Some(held) = &mut self.machine.held {
                held.wants = false;
            }
            let end = self.library.track(origin)?.and_then(|track| track.start);
            self.load(origin, Some(end.unwrap_or(0.0)), true)?;
            self.machine.moving = None;
            if let Some(held) = self.machine.held.as_mut().filter(|held| held.sound.is_some()) {
                (held.phase, held.start) = (Phase::Finished, Start::Finished);
            }
        } else {
            return self.finish();
        }
        self.has_played();
        self.note_opened()?;
        self.note_listening(false)
    }

    pub(super) fn finish(&mut self) -> Result<()> {
        self.drop_prepared();
        self.machine.moving = None;
        if let Some(held) = &mut self.machine.held {
            (held.wants, held.phase) = (false, Phase::Finished);
        }
        Ok(())
    }

    pub(super) fn forget_moves(&mut self) {
        (self.machine.moving, self.machine.skipped) = (None, None);
    }
}
