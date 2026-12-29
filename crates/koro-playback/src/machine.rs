//! What is played and what happens next. The state is here, and how an event goes through it.

mod changes;
mod moves;
mod readers;
mod sound;
mod speaking;

use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::Arc;

use koro_book::TextIdentity;
use koro_library::{Error, Progress, Result, Speech, Time, Track, TrackAudio, Uuid, Whereabouts};

use crate::next::Direction;
use crate::shown::{Failure, Go, Question, Shown, ShownReader, SpokenWord, State, Waiting};
use crate::speech::{Speeches, Spoken};
use crate::{Action, Answer, Button, Command, Event, Place, ReaderId, Report, Shelf, Source, Target};

/// Moves of the sound that are no moves: a player rounds.
const ROUNDING: f64 = 0.1;

#[derive(Default)]
pub struct Machine {
    held: Option<Held>,
    /// The one in front last.
    readers: Vec<Reader>,
    rate: Option<f64>,
    /// The number of the last command.
    number: u64,
    /// The number of the last `Activate`, until the audio session is let go.
    activation: Option<u64>,
    /// An interruption stopped the sound, and the user did nothing since.
    is_interrupted: bool,
    /// The system shows what is held, since it was played here.
    is_offered: bool,
    moving: Option<Moving>,
    prepared: Preparation,
    /// With the entry it is about.
    question: Option<(Question, Uuid)>,
    skipped: Option<String>,
    /// What was heard before the library could not be read any more. It is noted as soon as that works again.
    owed: Option<Owed>,
    /// None when it has to be read.
    around: Option<Around>,
    /// The voice of the app.
    voice: Option<Speech>,
    engines: Vec<String>,
    speeches: Arc<Speeches>,
    /// What was shown last.
    shown: Shown,
}

/// The entry the player has.
struct Held {
    track: Track,
    phase: Phase,
    sound: Option<Sound>,
    /// The user wants it to play, apart from the sound being ready.
    wants: bool,
    /// Else it was only opened, and goes with its reader.
    has_played: bool,
    seconds: f64,
    /// The seconds the library knows.
    noted_seconds: f64,
    /// The place in the text it knows, while it is spoken.
    noted_offset: u32,
    /// A chapter was opened here, which is no reading yet: the place is noted with the next thing the user does.
    is_opened: bool,
    /// The next launch brings it back. A chapter that was only opened is not what played last.
    is_last: bool,
    start: Start,
    /// Nothing is spoken yet, so no word is shown.
    is_at_start: bool,
    /// Where the library says the user is. Something else came from another device.
    known: Whereabouts,
    /// When the place was noted last, or began to change.
    noted_at: u64,
}

/// What decided where the sound starts, as long as something is still to come of it: the audio, or how long it is. The rules
/// are in `docs/playback-start.md`.
#[derive(Debug, Clone, Copy, PartialEq)]
enum Start {
    /// At the seconds it has.
    Here,
    /// At the place the library had, with the seconds `at`. Whether that is the end is known once the audio is loaded: then
    /// it starts over, or at `over` if the user has moved since.
    Saved { at: f64, over: Option<f64> },
    /// It was heard to its end, at the seconds `at`, and starts over, unless the user goes elsewhere.
    Over { at: f64 },
    /// The player went back to its end, and it stays finished.
    Finished,
    /// There is no audio yet. A chapter was opened at this place in the text, which is not noted.
    Opened(u32),
    /// The same with a tapped word: it starts at the word, also at the first one.
    Tapped(u32),
    /// The same with the place where the user pressed Play. Another device has moved the saved one since. None is
    /// the start of the audio: the user was nowhere yet.
    Kept(Option<u32>),
}

/// Without audio there are no seconds.
const SAVED: Start = Start::Saved { at: 0.0, over: None };

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Phase {
    Loading,
    Ready,
    Finished,
    /// There is no sound. What can be spoken is only made once the user wants it.
    Waiting,
    Failed(FailedFor),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum FailedFor {
    NoAudio,
    Unplayable,
    Library,
}

struct Sound {
    /// Of its `Load`.
    number: u64,
    is_loaded: bool,
    duration: Option<f64>,
    /// The number of the seek that is open, and when it counts as done.
    seek: Option<(u64, u64)>,
    /// The end of a seek was never told, so nobody knows whether a time is from before it.
    is_unsure: bool,
    /// The sound is no file, but spoken.
    speech: Option<Arc<Spoken>>,
    /// The player waits for more speech.
    is_dry: bool,
}

struct Reader {
    id: ReaderId,
    book: Option<Uuid>,
    /// Where the user is in it.
    place: Place,
    follows: bool,
    is_away: bool,
    /// Where the audio of `place` starts, while it is not the one that is held. The user can move it.
    seconds: f64,
    /// They did, so it is not the place in the text.
    moved: Option<Moved>,
    /// How long that audio is, by its words: nobody knows it before it is loaded.
    length: Option<f64>,
    /// How far that is in the entry, 0 to 1.
    share: f64,
    go: Option<Go>,
    /// Where it goes with the sound.
    along: Option<SpokenWord>,
    /// The entry its text is at; none when only the app knows, after a link.
    at: Option<Uuid>,
    /// The place the library had of this entry. Another one came from another device.
    known: (Uuid, Option<(u32, Time)>),
}

/// The seconds of a reader mean something only in the audio they were chosen in.
struct Moved {
    audio: Option<String>,
    /// The word there.
    offset: u32,
}

/// The player goes from one entry to the next, until one can be played.
struct Moving {
    origin: Uuid,
    seconds: f64,
    direction: Direction,
    /// By a button. Else the entry before it ended.
    is_asked: bool,
    /// They could not be played.
    tried: HashSet<Uuid>,
}

#[derive(Default)]
struct Preparation {
    /// What follows was looked up for this approach to the end, also when that was nothing.
    is_checked: bool,
    next: Option<Prepared>,
}

/// Whether an entry is before the held one, and one after it.
struct Around {
    /// The entry, its folder, and how many others could not be played.
    of: (Uuid, Uuid, usize),
    found: (bool, bool),
}

struct Owed {
    /// None of speech.
    listened: Option<Progress>,
    /// The same as a place in the text, for other audio.
    read: Progress,
}

struct Prepared {
    /// Of its `Prepare`; speech has none.
    number: u64,
    entry: Uuid,
    sound: Upcoming,
    speech: Option<Arc<Spoken>>,
    has_failed: bool,
}

#[derive(Clone, PartialEq)]
enum Upcoming {
    File(PathBuf),
    Speech(Speech, TextIdentity),
}

/// One event on its way through the machine.
struct Turn<'a> {
    machine: &'a mut Machine,
    library: &'a dyn Shelf,
    now: u64,
    commands: Vec<Command>,
    failure: Option<String>,
    /// An occasion to store what was noted. Times come too often for that.
    is_due: bool,
}

impl Machine {
    pub fn new() -> Self {
        Self::default()
    }

    /// Takes an event at the time `now`, in milliseconds of a clock that is never set back.
    pub fn handle(&mut self, event: Event, now: u64, library: &dyn Shelf) -> Answer {
        let is_time = matches!(&event, Event::Sound { report: Report::Time(_), .. });
        let mut turn = Turn { machine: self, library, now, commands: vec![], failure: None, is_due: !is_time };
        if let Err(error) = turn.take(event) {
            turn.library_failed(&error);
        }
        let around = turn.around().unwrap_or_else(|error| {
            turn.library_failed(&error);
            (false, false)
        });
        let mut commands = turn.commands();
        commands.extend(turn.make());
        turn.go_along();
        turn.offer();
        let is_due = turn.is_due;
        let shown = turn.shown(around);
        let shown = (shown != self.shown).then(|| {
            self.shown = shown.clone();
            shown
        });
        let wants_speech = self.wants_speech();
        Answer { commands, shown, stores: is_due && library.has_notes(), wants_speech }
    }

    /// What the engine and the player work on.
    pub fn speeches(&self) -> Arc<Speeches> {
        self.speeches.clone()
    }

    /// The user wants to hear what is spoken now, or next.
    pub fn wants_speech(&self) -> bool {
        self.held.as_ref().is_some_and(|held| held.wants) && !self.speeches.is_empty()
    }

    /// The entry the user wants to hear, which waits for its chosen file to be aligned.
    pub fn awaited_file(&self) -> Option<Uuid> {
        let held = self.held.as_ref()?;
        (held.wants && held.phase == Phase::Waiting && held.track.has_chosen_file).then_some(held.track.id)
    }

    #[cfg(test)]
    pub fn number(&self) -> u64 {
        self.number
    }

    #[cfg(test)]
    pub fn is_unsure(&self) -> bool {
        self.held.as_ref().and_then(|held| held.sound.as_ref()).is_some_and(|sound| sound.is_unsure)
    }

    #[cfg(test)]
    pub fn owes(&self) -> bool {
        self.owed.is_some()
    }

    #[cfg(test)]
    pub fn seek_ends_at(&self) -> Option<u64> {
        self.held.as_ref()?.sound.as_ref()?.seek.map(|(_, until)| until)
    }

    fn rate(&self) -> f64 {
        self.rate.unwrap_or(1.0)
    }

    fn reader(&mut self, id: ReaderId) -> Option<&mut Reader> {
        self.readers.iter_mut().find(|reader| reader.id == id)
    }
}

impl Held {
    /// Another chapter of a book is a part of the same text.
    fn is_in_text_of(&self, track: &Track) -> bool {
        self.track.id == track.id
            || self.track.in_book && track.in_book && track.is_primary && self.track.folder == track.folder
    }

    /// Where the user is in a text without audio.
    fn waiting_offset(&self) -> u32 {
        match self.start {
            Start::Opened(offset) | Start::Tapped(offset) => offset,
            Start::Kept(offset) => offset.unwrap_or(0),
            _ => self.track.at.place.map_or(0, |(offset, _)| offset),
        }
    }

    /// Where the user is in the rest of a text that the words do not reach, while the paused sound is after them too. Only the
    /// library can say it.
    fn rest_offset(&self) -> Option<u32> {
        let (offset, _) = self.track.at.place?;
        let is_there = self.has_file() && !self.wants && self.track.is_after_words(self.seconds);
        (is_there && self.track.is_untimed(offset)).then_some(offset)
    }

    /// Where the sound is in the text.
    fn offset(&self) -> u32 {
        match &self.sound {
            Some(Sound { speech: Some(speech), .. }) => speech.offset(),
            Some(sound) => {
                self.rest_offset().or_else(|| self.track.offset_at(self.seconds, sound.duration)).unwrap_or(0)
            }
            None => self.waiting_offset(),
        }
    }

    /// The library has the place now.
    fn forget_opened(&mut self) {
        if let Start::Opened(_) | Start::Kept(_) = self.start {
            self.start = SAVED;
        }
    }

    /// Takes the track the library has now, with the same audio or still none.
    fn take_track(&mut self, new: Track) {
        if self.track.text != new.text {
            // The library knows where the place went.
            self.forget_opened();
            if let Start::Tapped(offset) = &mut self.start {
                *offset = new.at.place.map_or(0, |(offset, _)| offset);
            }
        }
        self.track = new;
    }

    /// The track the library has now, with a place from another device. While the user waits for the audio that changes nothing
    /// for them, and on a pause it is what came last.
    fn keep_start(&mut self, new: &Track) {
        let place = self.track.at.place;
        if self.phase != Phase::Waiting || self.track.text != new.text || place == new.at.place {
            return;
        }
        if !self.wants {
            self.start = SAVED;
        } else if let Start::Saved { .. } = self.start {
            self.start = Start::Kept(place.map(|(offset, _)| offset));
        }
    }

    fn place(&self) -> Place {
        Place { entry: self.track.id, offset: self.offset(), text: self.track.text.clone() }
    }

    fn speech(&self) -> Option<&Arc<Spoken>> {
        self.sound.as_ref()?.speech.as_ref()
    }

    /// The sound is a file.
    fn has_file(&self) -> bool {
        self.sound.as_ref().is_some_and(|sound| sound.speech.is_none())
    }

    /// The sound is somewhere else than the library knows.
    fn has_moved(&self) -> bool {
        match self.speech() {
            Some(_) => self.offset() != self.noted_offset,
            None => (self.seconds - self.noted_seconds).abs() > ROUNDING,
        }
    }

    /// How far it is in the entry, 0 to 1.
    fn share(&self) -> f64 {
        match self.sound.as_ref().and_then(|sound| sound.duration) {
            Some(duration) if duration > 0.0 => (self.seconds / duration).clamp(0.0, 1.0),
            _ if self.track.text_length == 0 => 0.0,
            _ => f64::from(self.offset()) / f64::from(self.track.text_length),
        }
    }

    /// The range of the spoken word.
    fn word(&self) -> Option<(u32, u32)> {
        self.sound.as_ref()?;
        if self.is_at_start && !self.wants {
            return None;
        }
        if let Some(speech) = self.speech() {
            return speech.range(!self.wants);
        }
        let words = &self.track.words;
        let spoken = words.iter().find(|word| word.start <= self.seconds && self.seconds < word.end);
        // The pause can fall in the silence between two words.
        let last = || words.iter().rfind(|word| word.start <= self.seconds);
        let rests = !self.wants && self.seconds > 0.0 && self.rest_offset().is_none();
        spoken.or_else(|| last().filter(|_| rests)).map(|word| (word.start_offset, word.end_offset))
    }
}

/// An entry without a file is spoken, waits for its recording to be aligned, or is a chapter that a book waits for. Only a file that is
/// gone is a failure.
fn waits(track: &Track) -> bool {
    track.in_book || track.has_chosen_file || track.audio != TrackAudio::Lost
}

impl Turn<'_> {
    fn command(&mut self, action: Action) -> u64 {
        self.machine.number += 1;
        self.commands.push(Command { number: self.machine.number, action });
        self.machine.number
    }

    /// The commands of this event. What was meant for a sound that is not there any more is left out, and a sound that is
    /// loaded now plays from its `Load` on.
    fn commands(&mut self) -> Vec<Command> {
        let mut commands = std::mem::take(&mut self.commands);
        let ends =
            |command: &Command| matches!(command.action, Action::Load { .. } | Action::Speak { .. } | Action::Unload);
        let Some(last) = commands.iter().rposition(ends) else { return commands };
        let mut index = 0;
        commands.retain(|command| {
            index += 1;
            let is_of_sound = matches!(command.action, Action::Start | Action::Stop | Action::Seek { .. });
            // A seek after `Load` or `Speak` stays: its end is waited for.
            index > last && matches!(command.action, Action::Seek { .. }) || !is_of_sound
        });
        let wants = self.machine.held.as_ref().is_some_and(|held| held.wants);
        for command in &mut commands {
            if let Action::Load { plays, .. } | Action::Speak { plays, .. } | Action::Seek { plays, .. } =
                &mut command.action
            {
                *plays = wants;
            }
        }
        commands
    }

    /// Notes what the user did. What means nothing any more, since the text or the audio is another one or the entry is
    /// gone, is no failure: the library tells of that change next. Says whether it was noted.
    fn note(&mut self, progress: &[Progress]) -> Result<bool> {
        match self.library.note(progress) {
            Err(
                Error::OtherText
                | Error::OtherAudio
                | Error::EntryDeleted
                | Error::FolderDeleted
                | Error::InvalidNumber,
            ) => Ok(false),
            Err(error) => Err(error),
            Ok(()) => {
                for reader in &mut self.machine.readers {
                    let entry = reader.place.entry;
                    let is_of = |progress: &Progress| matches!(progress, Progress::Read { entry: of, .. } | Progress::Listened { entry: of, .. } if *of == entry);
                    if progress.iter().any(is_of) {
                        // When that cannot be read, the next change tells it.
                        let at = self.library.whereabouts(entry).ok().flatten();
                        reader.known = at.map_or((Uuid::nil(), None), |at| (entry, at.place));
                    }
                }
                Ok(true)
            }
        }
    }

    /// What was noted just now came from here.
    fn remember(&mut self, entry: bool, book: bool) -> Result<()> {
        let Some(held) = &mut self.machine.held else { return Ok(()) };
        if let Some(at) = self.library.whereabouts(held.track.id)? {
            if entry {
                (held.known.place, held.known.listened_at) = (at.place, at.listened_at);
            }
            if book {
                held.known.book = at.book;
            }
            held.track.at = at;
        }
        Ok(())
    }

    fn library_failed(&mut self, error: &Error) {
        self.failure = Some(error.to_string());
        self.machine.around = None;
        if let Some(held) = &self.machine.held
            && let Some(sound) = &held.sound
            && (sound.speech.is_some() || held.track.audio_hash.is_some())
            && held.has_played
            && (held.wants || !held.is_opened)
            && held.has_moved()
        {
            let audio = held.track.audio_hash.clone().filter(|_| sound.speech.is_none());
            let (seconds, duration) = (held.seconds, sound.duration);
            let Place { entry, offset, text } = held.place();
            self.machine.owed = Some(Owed {
                listened: audio.map(|audio| Progress::Listened {
                    entry,
                    audio,
                    seconds,
                    duration,
                    place: None,
                    moves_book: true,
                }),
                read: Progress::Read { entry, offset, text },
            });
        }
        self.fail(FailedFor::Library);
    }

    /// Notes what was heard before a read failed. While it still fails nothing is lost.
    fn pay(&mut self) {
        let Some(owed) = self.machine.owed.take() else { return };
        let listened = owed.listened.as_ref().map_or(Ok(false), |listened| self.note(std::slice::from_ref(listened)));
        let noted = match listened {
            Ok(false) => self.note(std::slice::from_ref(&owed.read)),
            result => result,
        };
        if noted.is_err() {
            self.machine.owed = Some(owed);
        }
    }

    // Events.

    fn take(&mut self, event: Event) -> Result<()> {
        self.pay();
        match event {
            Event::Button { from, button } => self.press(from, button),
            Event::Reader { reader, event } => self.read(reader, event),
            Event::Sound { number, report } => self.report(number, report),
            Event::InterruptionBegan => {
                // It can begin again before it ended.
                let wanted = self.machine.is_interrupted || self.machine.held.as_ref().is_some_and(|held| held.wants);
                // The system took the audio session.
                self.machine.activation = None;
                self.pause()?;
                self.machine.is_interrupted = wanted;
                Ok(())
            }
            Event::InterruptionEnded { resumes } => {
                if std::mem::take(&mut self.machine.is_interrupted) && resumes {
                    self.start()
                } else {
                    Ok(())
                }
            }
            Event::OutputLost => self.pause(),
            Event::WentToBackground | Event::Quitting => self.save(false, None),
            Event::CameToFront => Ok(()),
            Event::LibraryChanged(changes) => self.library_changed(&changes),
            Event::VoiceChosen(voice) => {
                self.machine.voice = Some(voice);
                self.voice_changed()
            }
            Event::EnginesChanged(engines) => {
                self.machine.engines = engines;
                self.voice_changed()
            }
            Event::Launched => self.launched(),
        }
    }

    /// Brings back the entry that played last, paused.
    fn launched(&mut self) -> Result<()> {
        if self.machine.held.is_some() {
            return Ok(());
        }
        if let Some(id) = self.library.playing_entry()?
            && let Some(track) = self.library.track(id)?
            && (track.file().is_some() || waits(&track))
        {
            self.load(id, None, false)?;
            self.has_played();
            if let Some(held) = &mut self.machine.held {
                held.is_last = true;
            }
        }
        Ok(())
    }

    fn has_played(&mut self) {
        if let Some(held) = &mut self.machine.held {
            held.has_played = true;
        }
    }

    // Buttons.

    fn press(&mut self, from: Source, button: Button) -> Result<()> {
        let held = self.machine.held.as_ref();
        let (controls, controlled) = match from {
            Source::Reader(id) => {
                let reader = self.machine.readers.iter().find(|reader| reader.id == id);
                let Some(reader) = reader else { return Ok(()) };
                let held = held.filter(|held| reader.controls(held));
                (held.is_some(), Some(held.map_or(reader.place.entry, |held| held.track.id)))
            }
            Source::MiniPlayer | Source::System => (held.is_some(), held.map(|held| held.track.id)),
        };
        if let Button::Seek { entry, .. } = button
            && controlled != Some(entry)
        {
            // The seconds are those of another entry.
            return Ok(());
        }
        if button == Button::Play
            || controls && !matches!(button, Button::SetRate(_) | Button::Confirm | Button::Decline)
        {
            // The user takes over from the system.
            self.machine.is_interrupted = false;
        }
        match button {
            Button::Play => self.play(from),
            Button::Pause if controls => {
                self.pause()?;
                self.take_arrived_book_place()
            }
            Button::Seek { entry, to: Target::Offset { offset, text } } if !controls || self.has_failed() => {
                self.choose(from, Place { entry, offset, text })
            }
            Button::Seek { to, .. } if controls => self.seek(from, to),
            Button::Skip(seconds) if controls => self.skip(from, seconds),
            Button::Seek { to: Target::Seconds(seconds), .. } => self.move_reader(from, |_| Some(seconds)),
            Button::Skip(seconds) => self.move_reader(from, |reader| Some(reader.seconds + seconds)),
            Button::Next if controls => self.ask_to_move(from, Direction::Forward),
            Button::Previous if controls => self.ask_to_move(from, Direction::Backward),
            Button::Confirm => {
                let Some((question, entry)) = self.machine.question.take() else { return Ok(()) };
                if self.machine.held.as_ref().is_some_and(|held| held.track.id == entry) {
                    self.machine.is_interrupted = false;
                    self.move_on(question.from, question.direction)?;
                }
                Ok(())
            }
            Button::Decline => {
                self.machine.question = None;
                Ok(())
            }
            Button::Close if from == Source::MiniPlayer || controls => self.close(),
            Button::SetRate(rate) => {
                if rate.is_finite() && rate > 0.0 && rate != self.machine.rate() {
                    self.machine.rate = Some(rate);
                    if self.machine.held.as_ref().is_some_and(|held| held.sound.is_some()) {
                        self.command(Action::SetRate(rate));
                    }
                }
                Ok(())
            }
            Button::Pause | Button::Seek { .. } | Button::Next | Button::Previous | Button::Close => Ok(()),
        }
    }

    fn has_failed(&self) -> bool {
        self.machine.held.as_ref().is_some_and(|held| matches!(held.phase, Phase::Failed(_)))
    }

    /// There is only the text to move in, and nothing waits there for its audio: the user has chosen the place.
    fn choose(&mut self, from: Source, place: Place) -> Result<()> {
        let Source::Reader(id) = from else { return Ok(()) };
        self.read_in(id, place.clone(), true, true)?;
        self.machine.number += 1;
        let number = self.machine.number;
        if let Some(reader) = self.machine.reader(id) {
            reader.go = Some(Go { number, place });
        }
        Ok(())
    }

    fn play(&mut self, from: Source) -> Result<()> {
        if let Source::Reader(id) = from {
            let Some(reader) = self.machine.reader(id) else { return Ok(()) };
            let (place, follows) = (reader.place.clone(), reader.follows);
            let held = self.machine.held.as_ref();
            let shows = held.is_some_and(|held| self.machine.readers.iter().any(|r| r.id == id && r.shows(held)));
            let plays_here = held.is_some_and(|held| held.wants && held.track.id == place.entry);
            // The text leads: it plays where the reader is.
            if !(follows && shows || plays_here) && !self.go_to(id, &place)? {
                return Ok(());
            }
        }
        self.start()?;
        self.follow(from, false);
        Ok(())
    }

    /// Puts the player at the place a reader shows, or at the seconds the user moved it to. Says whether the entry is there.
    fn go_to(&mut self, id: ReaderId, place: &Place) -> Result<bool> {
        let Some(track) = self.library.track(place.entry)? else { return Ok(false) };
        self.catch_up(&track)?;
        let seconds = self.machine.reader(id).and_then(|reader| {
            reader.refresh(&track);
            reader.moved.as_ref().map(|_| reader.seconds)
        });
        let moved = match seconds {
            Some(seconds) if track.file().is_some() => {
                self.load(track.id, Some(seconds), false)?;
                true
            }
            // Nothing is left to hear there, so it starts over.
            _ if place.text == track.text && place.offset >= track.text_length => {
                let has_sound =
                    self.machine.held.as_ref().is_some_and(|held| held.track.id == track.id && held.sound.is_some());
                if has_sound {
                    self.start_over()?;
                } else if track.file().is_some() {
                    self.load(track.id, Some(0.0), false)?;
                } else {
                    self.move_sound_to(&track, 0, true, false)?;
                }
                true
            }
            _ if place.text == track.text => {
                let is_saved = track.at.place.is_some_and(|(offset, _)| offset == place.offset);
                self.move_sound_to(&track, place.offset, false, is_saved)?
            }
            // The text was edited since. The library knows where the place went.
            _ => {
                let read = Progress::Read { entry: place.entry, offset: place.offset, text: place.text.clone() };
                self.note(&[read])?;
                self.load(track.id, None, false)?;
                false
            }
        };
        if moved {
            self.wait_to_note();
        }
        Ok(true)
    }

    /// The place is noted with the next thing the user does.
    fn wait_to_note(&mut self) {
        if let Some(held) = &mut self.machine.held {
            held.is_opened = true;
        }
    }

    /// The user wants what is held to play.
    fn start(&mut self) -> Result<()> {
        let Some(held) = &self.machine.held else { return Ok(()) };
        let id = held.track.id;
        let was_waiting = held.phase == Phase::Waiting;
        if held.sound.is_none() {
            // Also while it waits: the audio may have come, or the library can be read again.
            let Some(track) = self.library.track(id)? else { return self.entry_is_gone() };
            if held.phase != Phase::Waiting || track.file().is_some() {
                if let Some(held) = &mut self.machine.held {
                    held.keep_start(&track);
                }
                if self.load_awaited(&track)?.1 {
                    return Ok(());
                }
            }
        }
        self.forget_moves();
        let Some(held) = &mut self.machine.held else { return Ok(()) };
        held.has_played = true;
        if held.start == Start::Finished {
            held.start = Start::Here;
        }
        if held.sound.is_none() && held.phase != Phase::Waiting || held.wants {
            return if was_waiting { self.awaited_came() } else { Ok(()) };
        }
        held.wants = true;
        held.noted_at = self.now;
        if held.sound.is_some() {
            if let Start::Over { at } = held.start {
                // Now its beginning is where the user is, and the library still has the end.
                (held.start, held.noted_seconds) = (Start::Here, at);
            }
            let starts_over = held.phase == Phase::Finished;
            self.activate();
            if starts_over {
                self.start_over()?;
            } else {
                self.command(Action::Start);
            }
        }
        self.speak_from_rest()?;
        self.note_opened()?;
        self.note_listening(false)
    }

    fn start_over(&mut self) -> Result<()> {
        if self.machine.held.as_ref().is_some_and(|held| held.speech().is_some()) {
            return self.go_to_word(0);
        }
        self.move_sound(0.0);
        Ok(())
    }

    /// The audio that the user waited for is there. Meanwhile they can have read elsewhere in the book; now the sound leads.
    fn awaited_came(&mut self) -> Result<()> {
        let Some(held) = self.machine.held.as_ref().filter(|held| held.wants && held.sound.is_some()) else {
            return Ok(());
        };
        if held.is_opened {
            return self.save(true, Some(true));
        }
        let Place { entry, mut offset, text } = held.place();
        if let Some((read, _)) = held.track.at.place.filter(|_| matches!(held.start, Start::Saved { .. }))
            && held.track.is_untimed(read)
        {
            // The audio cannot say where in the rest of the text the user is.
            offset = read;
        }
        if held.track.at.book.as_ref().is_some_and(|(book, _)| (book.entry, book.offset) == (entry, offset)) {
            return Ok(());
        }
        self.note(&[Progress::CameTo { entry, offset, text }])?;
        self.remember(false, true)
    }

    /// Loads audio that came while the entry waited for it, or another one. Says where it starts, none for the saved place, and
    /// whether the place is noted with it.
    fn load_awaited(&mut self, track: &Track) -> Result<(Option<f64>, bool)> {
        let kept = self.machine.held.as_ref().and_then(|held| match held.start {
            Start::Kept(offset) if held.track.text == track.text => offset.filter(|offset| *offset < track.text_length),
            _ => None,
        });
        let at = self.audio_start(track);
        self.load(track.id, at, false)?;
        // The audio cannot say where in the rest of the text the user is.
        let Some(offset) = kept.filter(|offset| track.is_untimed(*offset)) else { return Ok((at, false)) };
        self.save_in_rest(offset)?;
        Ok((at, true))
    }

    /// Where audio starts that came while the entry waited for it; none for the saved place.
    fn audio_start(&self, track: &Track) -> Option<f64> {
        let held = self.machine.held.as_ref().filter(|held| held.phase == Phase::Waiting)?;
        if held.track.text != track.text {
            return None;
        }
        match held.start {
            Start::Tapped(offset) => track.time_of(offset),
            Start::Opened(offset) => track.resume_time(offset),
            // At the end nothing is left to hear, so it starts over.
            Start::Kept(Some(offset)) if offset < track.text_length => track.resume_time(offset),
            Start::Kept(_) => Some(0.0),
            _ => None,
        }
    }

    fn activate(&mut self) {
        self.machine.activation = Some(self.command(Action::Activate));
    }

    fn deactivate(&mut self) {
        if self.machine.activation.take().is_some() {
            self.command(Action::Deactivate);
        }
    }

    fn pause(&mut self) -> Result<()> {
        self.machine.is_interrupted = false;
        let Some(held) = &mut self.machine.held else { return Ok(()) };
        if !std::mem::take(&mut held.wants) {
            return Ok(());
        }
        let (id, has_sound) = (held.track.id, held.sound.is_some());
        self.drop_prepared();
        if has_sound {
            self.command(Action::Stop);
        } else {
            // Nothing was heard, so a place that came meanwhile is taken now.
            return self.take_arrived_place();
        }
        // Of a place that came while it played this one is the later, however little was heard since.
        let known = self.machine.held.as_ref().map(|held| held.known.clone());
        let arrived = self.library.whereabouts(id)?.is_some_and(|at| Some(at) != known);
        self.save(arrived, Some(true))
    }

    fn seek(&mut self, from: Source, target: Target) -> Result<()> {
        let Some(held) = &self.machine.held else { return Ok(()) };
        if held.sound.is_none() {
            // A chapter that waits has only a text.
            if let (Phase::Waiting, Target::Offset { offset, text }) = (held.phase, target) {
                let entry = held.track.id;
                self.note(&[Progress::Read { entry, offset, text }])?;
                self.remember(true, true)?;
                if let Some(held) = &mut self.machine.held {
                    held.start = SAVED;
                }
                self.note_used()?;
                self.follow(from, false);
                self.go(from);
            }
            return Ok(());
        }
        if held.speech().is_some() {
            return match target {
                Target::Offset { offset, text } if text == held.track.text => {
                    self.go_to_word(offset)?;
                    self.moved_by(from)
                }
                _ => Ok(()),
            };
        }
        let seconds = match target {
            Target::Seconds(seconds) => Some(seconds),
            Target::Offset { offset, text } if text == held.track.text => held.track.resume_time(offset),
            Target::Offset { .. } => None,
        };
        let Some(seconds) = seconds.filter(|seconds| seconds.is_finite()) else { return Ok(()) };
        self.move_sound(seconds);
        self.moved_by(from)
    }

    /// The user of `from` has moved the sound.
    fn moved_by(&mut self, from: Source) -> Result<()> {
        let held = self.machine.held.as_ref();
        if let Some(held) = held.filter(|held| held.phase == Phase::Waiting) {
            // It is spoken from there with the next Play.
            let Place { entry, offset, text } = held.place();
            self.note(&[Progress::Read { entry, offset, text }])?;
            self.remember(true, true)?;
            if let Some(held) = &mut self.machine.held {
                held.forget_opened();
            }
        }
        let has_played = self.machine.held.as_ref().is_some_and(|held| held.has_played);
        self.save(true, Some(has_played))?;
        self.note_used()?;
        self.follow(from, false);
        self.go(from);
        Ok(())
    }

    // What the library is told.

    /// Notes where the sound is, when it moved since. `moves_book`: also the place of the book, by default while it plays.
    fn save(&mut self, is_forced: bool, moves_book: Option<bool>) -> Result<()> {
        let Some(held) = &mut self.machine.held else { return Ok(()) };
        // Playing, the user has left what was only opened.
        let has_moved = held.has_moved() && (held.wants || !held.is_opened);
        // Speech has only a place in the text.
        if held.speech().is_some() {
            if is_forced || has_moved {
                let Place { entry, offset, text } = held.place();
                self.note(&[Progress::Read { entry, offset, text }])?;
                self.is_noted();
                self.remember(true, true)?;
            }
            return Ok(());
        }
        let Some(sound) = &held.sound else { return Ok(()) };
        let Some(audio) = held.track.audio_hash.clone().filter(|_| is_forced || has_moved) else { return Ok(()) };
        let moves_book = moves_book.unwrap_or(held.wants);
        let listened = Progress::Listened {
            entry: held.track.id,
            audio,
            seconds: held.seconds,
            duration: sound.duration,
            place: None,
            moves_book,
        };
        let Place { entry, offset, text } = held.place();
        if !self.note(&[listened])? {
            // The library has other audio already. There these seconds are a place in the text.
            if !moves_book {
                // It was only tried. Should it play before the player gets that audio, it is noted then.
                return Ok(());
            }
            self.note(&[Progress::Read { entry, offset, text }])?;
        }
        self.is_noted();
        self.remember(true, true)
    }

    /// The user reads at `offset`, in the rest of a text whose words stop before its end. The audio cannot say where in the
    /// rest that is, nor the text where the sound is, so both are noted.
    fn save_in_rest(&mut self, offset: u32) -> Result<()> {
        let Some(held) = &self.machine.held else { return Ok(()) };
        let (entry, text) = (held.track.id, held.track.text.clone());
        // Speech has only a place in the text. And before the audio is loaded its seconds can be the end, where nobody goes on:
        // `correct_start` notes them.
        let is_known = !matches!(held.start, Start::Saved { .. });
        let sound = held.sound.as_ref().filter(|sound| sound.speech.is_none() && is_known);
        let listened = sound.zip(held.track.audio_hash.clone()).map(|(sound, audio)| Progress::Listened {
            entry,
            audio,
            seconds: held.seconds,
            duration: sound.duration,
            place: Some((offset, text.clone())),
            moves_book: true,
        });
        let is_noted = listened.map_or(Ok(false), |listened| self.note(&[listened]))?;
        if !is_noted {
            self.note(&[Progress::Read { entry, offset, text }])?;
        }
        self.is_noted();
        self.remember(true, true)
    }

    /// The user listens to the held entry, or the player went to it for them: the next launch brings it back, and its
    /// folder resumes at it.
    fn note_opened(&mut self) -> Result<()> {
        let Some(held) = &mut self.machine.held else { return Ok(()) };
        held.is_last = true;
        let entry = held.track.id;
        self.note(&[Progress::Playing { entry: Some(entry) }, Progress::Opened { entry }]).map(drop)
    }

    /// The user did something with the held entry. If it was only opened before, now it is what they listen to.
    fn note_used(&mut self) -> Result<()> {
        if self.machine.held.as_ref().is_some_and(|held| held.has_played && !held.is_last) {
            return self.note_opened();
        }
        Ok(())
    }

    /// The book is where the sound is. On a pause only when the user chose the chapter (`is_chosen`).
    fn note_listening(&mut self, is_chosen: bool) -> Result<()> {
        let Some(held) = self.machine.held.as_mut().filter(|held| held.wants || is_chosen) else { return Ok(()) };
        if held.is_opened && held.sound.is_some() {
            return self.save(true, Some(true));
        }
        let Place { entry, offset, text } = held.place();
        let is_new = matches!(held.start, Start::Opened(_));
        held.forget_opened();
        let progress =
            if is_new { Progress::Read { entry, offset, text } } else { Progress::CameTo { entry, offset, text } };
        self.note(&[progress])?;
        self.remember(is_new, true)
    }
}

// What is shown.
impl Turn<'_> {
    /// Whether an entry is before the held one, and one after it. It is read again only when it can be another answer: a read
    /// that fails stops the sound.
    fn around(&mut self) -> Result<(bool, bool)> {
        let Some(held) = &self.machine.held else { return Ok((false, false)) };
        let tried = self.machine.moving.as_ref().map_or(0, |moving| moving.tried.len());
        let of = (held.track.id, held.track.folder, tried);
        if let Some(around) = self.machine.around.as_ref().filter(|around| around.of == of) {
            return Ok(around.found);
        }
        self.machine.around = None;
        let found = (self.neighbour(Direction::Backward)?.is_some(), self.neighbour(Direction::Forward)?.is_some());
        self.machine.around = Some(Around { of, found });
        Ok(found)
    }

    /// Only a wish to play brings an entry before the system, and then it stays there, also paused.
    fn offer(&mut self) {
        let was_offered = self.machine.is_offered;
        self.machine.is_offered = self.machine.held.as_ref().is_some_and(|held| {
            !matches!(held.phase, Phase::Failed(_)) && (held.wants || was_offered && held.has_played)
        });
    }

    fn shown(&self, (can_go_previous, can_go_next): (bool, bool)) -> Shown {
        let machine = &*self.machine;
        let rate = machine.rate();
        let around = (can_go_previous, can_go_next);
        let readers = machine.readers.iter().map(|reader| self.shown_reader(reader, around)).collect();
        let Some(held) = &machine.held else { return Shown { rate, readers, ..Shown::default() } };
        let state = match held.phase {
            Phase::Loading if held.wants => State::Preparing,
            Phase::Ready if held.wants && held.sound.as_ref().is_some_and(|sound| sound.is_dry) => State::Preparing,
            Phase::Ready if held.wants => State::Playing,
            Phase::Loading | Phase::Ready => State::Paused,
            Phase::Finished => State::Finished,
            Phase::Waiting if machine.can_speak(&held.track) => {
                if held.wants {
                    State::Preparing
                } else {
                    State::Paused
                }
            }
            Phase::Waiting => State::Waiting(match held.track.audio {
                _ if held.track.has_chosen_file => Waiting::File,
                TrackAudio::Freed => Waiting::Freed,
                TrackAudio::Missing | TrackAudio::Lost => Waiting::Missing,
                _ if held.track.text_length == 0 => Waiting::NoText,
                _ => Waiting::Model,
            }),
            Phase::Failed(FailedFor::NoAudio) => State::Failed(Failure::NoAudio),
            Phase::Failed(FailedFor::Unplayable) => State::Failed(Failure::Unplayable),
            Phase::Failed(FailedFor::Library) => State::Failed(match (&self.failure, &machine.shown.state) {
                (Some(reason), _) => Failure::Library(reason.clone()),
                (None, State::Failed(failure)) => failure.clone(),
                _ => Failure::Library(String::new()),
            }),
        };
        Shown {
            state,
            entry: Some(held.track.id),
            title: held.track.title.clone(),
            folder: Some(held.track.folder),
            in_book: held.track.in_book,
            is_wanted: held.wants,
            is_preview: !held.has_played,
            is_offered: machine.is_offered,
            seconds: held.seconds,
            duration: held.sound.as_ref().and_then(|sound| sound.duration),
            share: held.share(),
            rate,
            word: held.word().map(|(start, end)| SpokenWord {
                entry: held.track.id,
                start,
                end,
                text: held.track.text.clone(),
            }),
            can_seek: held.has_file(),
            can_skip: machine.can_skip(held),
            can_go_next,
            can_go_previous,
            question: machine.question.map(|(question, _)| question),
            skipped: machine.skipped.clone(),
            readers,
        }
    }

    fn shown_reader(&self, reader: &Reader, (can_go_previous, can_go_next): (bool, bool)) -> ShownReader {
        let held = self.machine.held.as_ref().filter(|held| reader.controls(held));
        ShownReader {
            reader: reader.id,
            follows: reader.follows,
            is_away: reader.is_away,
            entry: held.map_or(reader.place.entry, |held| held.track.id),
            controls_sound: held.is_some(),
            is_wanted: held.is_some_and(|held| held.wants),
            has_audio: held.map_or(reader.length.is_some(), Held::has_file),
            can_skip: held.map_or(reader.length.is_some(), |held| self.machine.can_skip(held)),
            can_go_next: held.is_some() && can_go_next,
            can_go_previous: held.is_some() && can_go_previous,
            seconds: held.map_or(reader.seconds, |held| held.seconds),
            duration: held.map_or(reader.length, |held| held.sound.as_ref()?.duration),
            share: held.map_or(reader.share, Held::share),
            along: reader.along.clone(),
            go: reader.go.clone(),
        }
    }
}
