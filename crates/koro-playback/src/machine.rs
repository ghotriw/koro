//! What is played and what happens next.

use std::collections::HashSet;
use std::path::PathBuf;

use koro_library::{AudioSource, Changes, Error, Progress, Result, Track, TrackAudio, Uuid, Whereabouts};

use crate::next::{Direction, next};
use crate::shown::{Failure, Go, Question, Shown, ShownReader, SpokenWord, State, Waiting};
use crate::{Action, Answer, Button, Command, Event, Place, ReaderEvent, ReaderId, Report, Shelf, Source, Target};

/// While it plays, the place is noted this often, in milliseconds.
const NOTE_EVERY: u64 = 15_000;
/// A seek whose end was not told counts as done after this long, in milliseconds.
const SEEK_LASTS: u64 = 2_000;
/// The next chapter is prepared this many seconds of listening before the end.
const PREPARE_BEFORE: f64 = 30.0;
/// So close to the end a saved place means that the entry starts over.
const END: f64 = 0.5;
/// From this share of a chapter on, leaving it by a button is asked about.
const ASK_FROM: f64 = 0.01;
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
    moving: Option<Moving>,
    prepared: Preparation,
    /// With the entry it is about.
    question: Option<(Question, Uuid)>,
    skipped: Option<String>,
    /// What was heard before the library could not be read any more. It is noted as soon as that works again.
    owed: Option<Owed>,
    /// None when it has to be read.
    around: Option<Around>,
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
    /// A chapter was opened here, which is no reading yet: the place is noted with the next thing the user does.
    is_opened: bool,
    /// The next launch brings it back. A chapter that was only opened is not what played last.
    is_last: bool,
    /// The place in the text where that was, while there is no audio.
    opened_at: Option<u32>,
    /// A word was tapped while there was no audio: it starts at the word, also at the first one.
    was_tapped: bool,
    /// Nothing is spoken yet, so no word is shown.
    is_at_start: bool,
    /// It was loaded at its saved place, so at the end it starts over.
    is_from_saved: bool,
    /// The player went back to its end: it stays finished once it is loaded.
    rests_finished: bool,
    /// Where the library says the user is. Something else came from another device.
    known: Whereabouts,
    /// When the place was noted last, or began to change.
    noted_at: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Phase {
    Loading,
    Ready,
    Finished,
    /// There is no audio here.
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
    listened: Progress,
    /// The same as a place in the text, for other audio.
    read: Progress,
}

struct Prepared {
    number: u64,
    entry: Uuid,
    file: PathBuf,
    has_failed: bool,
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
        let commands = turn.commands();
        turn.go_along();
        let is_due = turn.is_due;
        let shown = turn.shown(around);
        let shown = (shown != self.shown).then(|| {
            self.shown = shown.clone();
            shown
        });
        Answer { commands, shown, stores: is_due && library.has_notes() }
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
        self.opened_at.or(self.track.at.place.map(|(offset, _)| offset)).unwrap_or(0)
    }

    /// Where the sound is in the text.
    fn offset(&self) -> u32 {
        match &self.sound {
            Some(sound) => self.track.offset_at(self.seconds, sound.duration).unwrap_or(0),
            None => self.waiting_offset(),
        }
    }

    fn place(&self) -> Place {
        Place { entry: self.track.id, offset: self.offset(), text: self.track.text.clone() }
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
        let words = &self.track.words;
        let spoken = words.iter().find(|word| word.start <= self.seconds && self.seconds < word.end);
        // The pause can fall in the silence between two words.
        let last = || words.iter().rfind(|word| word.start <= self.seconds);
        let rests = !self.wants && self.seconds > 0.0;
        spoken.or_else(|| last().filter(|_| rests)).map(|word| (word.start_offset, word.end_offset))
    }
}

impl Reader {
    /// Puts it where the audio of its place starts, by default at the word there.
    fn rest(&mut self, track: &Track, start: Option<f64>) {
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
    fn refresh(&mut self, track: &Track) {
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
    fn shows(&self, held: &Held) -> bool {
        match self.book {
            Some(book) => held.track.in_book && held.track.is_primary && held.track.folder == book,
            None => self.place.entry == held.track.id,
        }
    }

    /// Whether its bar controls the sound: that of the spoken chapter while it follows, else of the one that is read.
    fn controls(&self, held: &Held) -> bool {
        self.shows(held) && (self.follows || self.place.entry == held.track.id)
    }
}

/// An entry without a file is spoken, or is a chapter that a book waits for. Only a file that is gone, or one that the user
/// has to choose, is a failure.
fn waits(track: &Track) -> bool {
    track.in_book || track.audio != TrackAudio::Lost && track.audio_source == AudioSource::Speech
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
        let ends = |command: &Command| matches!(command.action, Action::Load { .. } | Action::Unload);
        let Some(last) = commands.iter().rposition(ends) else { return commands };
        let mut index = 0;
        commands.retain(|command| {
            index += 1;
            let is_of_sound = matches!(command.action, Action::Start | Action::Stop | Action::Seek { .. });
            // A seek after `Load` stays: its end is waited for.
            index > last && matches!(command.action, Action::Seek { .. }) || !is_of_sound
        });
        let wants = self.machine.held.as_ref().is_some_and(|held| held.wants);
        for command in &mut commands {
            if let Action::Load { plays, .. } | Action::Seek { plays, .. } = &mut command.action {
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
            result => result.map(|()| true),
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
            && let Some((sound, audio)) = held.sound.as_ref().zip(held.track.audio_hash.clone())
            && held.has_played
            && (held.wants || !held.is_opened)
            && (held.seconds - held.noted_seconds).abs() > ROUNDING
        {
            let (seconds, duration) = (held.seconds, sound.duration);
            let Place { entry, offset, text } = held.place();
            self.machine.owed = Some(Owed {
                listened: Progress::Listened { entry, audio, seconds, duration, moves_book: true },
                read: Progress::Read { entry, offset, text },
            });
        }
        self.fail(FailedFor::Library);
    }

    /// Notes what was heard before a read failed. While it still fails nothing is lost.
    fn pay(&mut self) {
        let Some(owed) = self.machine.owed.take() else { return };
        let noted = match self.note(std::slice::from_ref(&owed.listened)) {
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
            Button::Pause if controls => self.pause(),
            Button::Seek { entry, to: Target::Offset { offset, text } } if !controls || self.has_failed() => {
                self.choose(from, Place { entry, offset, text })
            }
            Button::Seek { to, .. } if controls => self.seek(from, to),
            Button::Skip(seconds) if controls => {
                let now = self.machine.held.as_ref().map_or(0.0, |held| held.seconds);
                self.seek(from, Target::Seconds(now + seconds))
            }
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
                    self.move_sound(0.0)
                } else {
                    _ = self.move_sound_to(&track, 0, true, Some(0.0))?
                }
                true
            }
            _ if place.text == track.text => {
                let is_saved = track.at.place.is_some_and(|(offset, _)| offset == place.offset);
                self.move_sound_to(&track, place.offset, false, track.start.filter(|_| is_saved))?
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
                let at = self.audio_start(&track);
                self.load(id, at, false)?;
            }
        }
        self.forget_moves();
        let Some(held) = &mut self.machine.held else { return Ok(()) };
        held.has_played = true;
        held.rests_finished = false;
        if held.sound.is_none() && held.phase != Phase::Waiting || held.wants {
            return if was_waiting { self.awaited_came() } else { Ok(()) };
        }
        held.wants = true;
        held.noted_at = self.now;
        if held.sound.is_some() {
            let starts_over = held.phase == Phase::Finished;
            self.activate();
            if starts_over { self.seek_sound(0.0) } else { _ = self.command(Action::Start) }
        }
        self.note_opened()?;
        self.note_listening(false)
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
        if let Some((read, _)) = held.track.at.place.filter(|_| held.is_from_saved)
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

    /// Where audio starts that came while the entry waited for it; none for the saved place.
    fn audio_start(&self, track: &Track) -> Option<f64> {
        let held = self.machine.held.as_ref().filter(|held| held.phase == Phase::Waiting)?;
        if held.was_tapped {
            return track.at.place.and_then(|(offset, _)| track.time_of(offset));
        }
        held.opened_at.filter(|_| held.track.text == track.text).and_then(|offset| track.resume_time(offset))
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
                    (held.opened_at, held.was_tapped) = (None, false);
                }
                self.note_used()?;
                self.follow(from, false);
                self.go(from);
            }
            return Ok(());
        }
        let seconds = match target {
            Target::Seconds(seconds) => Some(seconds),
            Target::Offset { offset, text } if text == held.track.text => held.track.resume_time(offset),
            Target::Offset { .. } => None,
        };
        let Some(seconds) = seconds.filter(|seconds| seconds.is_finite()) else { return Ok(()) };
        self.move_sound(seconds);
        let has_played = self.machine.held.as_ref().is_some_and(|held| held.has_played);
        self.save(true, Some(has_played))?;
        self.note_used()?;
        self.follow(from, false);
        self.go(from);
        Ok(())
    }

    /// Moves where a reader begins that does not have the sound.
    fn move_reader(&mut self, from: Source, to: impl FnOnce(&Reader) -> Option<f64>) -> Result<()> {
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
    fn follow(&mut self, from: Source, comes_back: bool) {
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
    fn go(&mut self, from: Source) {
        let Some(held) = self.machine.held.as_ref().filter(|held| !held.wants) else { return };
        let place = held.place();
        self.machine.number += 1;
        let number = self.machine.number;
        for reader in &mut self.machine.readers {
            let is_meant = from == Source::Reader(reader.id) || reader.shows(held);
            if is_meant && reader.follows && !reader.is_away {
                reader.go = Some(Go { number, place: place.clone() });
                reader.at = Some(place.entry);
            }
        }
    }

    /// Works out where the text of each reader is taken, after all else.
    fn go_along(&mut self) {
        for reader in &mut self.machine.readers {
            let held = self.machine.held.as_ref().filter(|held| held.track.text_length > 0);
            let Some(held) = held.filter(|held| reader.follows && !reader.is_away && reader.controls(held)) else {
                reader.along = None;
                continue;
            };
            let (entry, text) = (held.track.id, &held.track.text);
            let range = match held.word() {
                Some(word) => Some(word),
                None if held.sound.is_none() => {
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

    // From one entry to the next.

    fn neighbour(&self, direction: Direction) -> Result<Option<Uuid>> {
        let Some(held) = &self.machine.held else { return Ok(None) };
        let queue = self.library.queue(held.track.folder)?;
        let none = HashSet::new();
        let tried = self.machine.moving.as_ref().map_or(&none, |moving| &moving.tried);
        Ok(next(&queue, held.track.id, direction, held.track.in_book, tried).map(|item| item.id))
    }

    /// Next or Previous. A book asks first, since the other chapter opens at its beginning.
    fn ask_to_move(&mut self, from: Source, direction: Direction) -> Result<()> {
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

    fn move_on(&mut self, from: Source, direction: Direction) -> Result<()> {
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
    fn advance(&mut self) -> Result<()> {
        let Some(moving) = &self.machine.moving else { return self.finish() };
        let (direction, is_asked, origin, seconds) = (moving.direction, moving.is_asked, moving.origin, moving.seconds);
        let from = self.machine.held.as_ref().map(|held| held.track.id);
        if let Some(next) = self.neighbour(direction)? {
            if !is_asked {
                self.begin_chapter(next)?;
            }
            self.load(next, None, true)?;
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
                (held.phase, held.rests_finished) = (Phase::Finished, true);
            }
        } else {
            return self.finish();
        }
        self.has_played();
        self.note_opened()?;
        self.note_listening(false)
    }

    fn finish(&mut self) -> Result<()> {
        self.drop_prepared();
        self.machine.moving = None;
        if let Some(held) = &mut self.machine.held {
            (held.wants, held.phase) = (false, Phase::Finished);
        }
        Ok(())
    }

    fn forget_moves(&mut self) {
        (self.machine.moving, self.machine.skipped) = (None, None);
    }

    // The sound.

    /// Gives the player the entry, at `at` or where the user was. The one it has goes on playing or resting. Another one is
    /// paused, unless `keeps` says that playing goes over to it.
    fn load(&mut self, id: Uuid, at: Option<f64>, keeps: bool) -> Result<()> {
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
            is_opened: false,
            is_last,
            opened_at: None,
            was_tapped: false,
            is_at_start: !wants && seconds == 0.0,
            is_from_saved: at.is_none(),
            rests_finished: false,
            known: track.at.clone(),
            noted_at: self.now,
            track,
        };
        let Some(file) = file else {
            let waits = waits(&held.track);
            held.phase = Phase::Waiting;
            self.machine.held = Some(held);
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
        held.sound = Some(Sound { number, is_loaded: false, duration: None, seek: None, is_unsure: false });
        self.machine.held = Some(held);
        if wants && self.machine.activation.is_none() {
            self.activate();
        }
        Ok(())
    }

    fn seek_sound(&mut self, seconds: f64) {
        let Some(wants) = self.machine.held.as_ref().map(|held| held.wants) else { return };
        let number = self.command(Action::Seek { seconds, plays: wants });
        let until = self.now + SEEK_LASTS;
        let Some(held) = &mut self.machine.held else { return };
        let Some(sound) = &mut held.sound else { return };
        sound.seek = Some((number, until));
        held.seconds = seconds;
        // Moving in an entry that ended does not make it unfinished: the player is only somewhere else.
        held.phase = if sound.is_loaded { Phase::Ready } else { Phase::Loading };
        held.rests_finished = false;
    }

    /// The user moves the sound.
    fn move_sound(&mut self, seconds: f64) {
        let Some(held) = &mut self.machine.held else { return };
        let end = held.sound.as_ref().and_then(|sound| sound.duration).unwrap_or(f64::INFINITY);
        (held.is_from_saved, held.is_at_start) = (false, false);
        self.seek_sound(seconds.min(end).max(0.0));
    }

    /// Puts the paused player at `offset` of the text, and loads it if needed. At the word it is at already, its exact
    /// seconds stay. `is_named`: the user chose the place, and the start of a chapter is then the start of its audio.
    /// `exact` are the seconds of the place in an entry that is loaded now, when they are known. Says whether the sound moved.
    fn move_sound_to(&mut self, track: &Track, offset: u32, is_named: bool, exact: Option<f64>) -> Result<bool> {
        let held = self.machine.held.as_ref().filter(|held| held.track.id == track.id);
        let has_played = self.machine.held.as_ref().is_some_and(|held| held.has_played);
        if let Some(held) = held.filter(|held| held.sound.is_some()) {
            if is_named && offset == 0 && track.in_book {
                self.move_sound(0.0);
                return Ok(true);
            }
            // At the end no word is spoken any more, also not the last one.
            let is_over = held.phase == Phase::Finished || held.offset() >= track.text_length;
            let is_same_word = !is_over && track.time_of(offset) == track.time_of(held.offset());
            let Some(seconds) = track.resume_time(offset).filter(|_| !is_same_word) else { return Ok(false) };
            self.move_sound(seconds);
            return Ok(true);
        }
        let is_waiting = held.is_some_and(|held| held.phase == Phase::Waiting);
        if track.file().is_some() {
            self.load(track.id, exact.or(track.resume_time(offset)).or(Some(0.0)), false)?;
        } else {
            if !is_waiting {
                self.load(track.id, Some(0.0), false)?;
            }
            if let Some(held) = self.machine.held.as_mut().filter(|held| held.track.id == track.id) {
                (held.opened_at, held.was_tapped) = (Some(offset), false);
            }
        }
        if has_played {
            self.has_played();
        }
        Ok(true)
    }

    fn report(&mut self, number: u64, report: Report) -> Result<()> {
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
            Report::Loaded(_) | Report::Failed | Report::Time(_) | Report::Ended => {}
        }
        let Some(held) = &mut self.machine.held else { return Ok(()) };
        let Some(sound) = held.sound.as_mut().filter(|sound| sound.number == number) else { return Ok(()) };
        // From before it or not, the end is where a seek to the end leads. It is told once, and maybe before `Sought`.
        // Also just short of it: to lose the last half second is better than to wait for an end that was told already.
        let is_end = sound.duration.is_some_and(|duration| held.seconds >= duration - END);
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
                held.phase = if held.rests_finished { Phase::Finished } else { Phase::Ready };
                self.machine.moving = None;
                self.correct_start()
            }
            Report::Failed if !sound.is_loaded => self.load_failed(),
            Report::Failed => {
                self.save(false, None)?;
                self.fail(FailedFor::Unplayable);
                Ok(())
            }
            Report::Time(_) | Report::Ended if is_seeking => Ok(()),
            // Only a seek goes back. Else it is a late one, or the player rounds.
            Report::Time(seconds) if !sound.is_unsure && seconds < held.seconds => Ok(()),
            Report::Time(seconds) if held.wants && held.phase == Phase::Ready && seconds.is_finite() => {
                let left = sound.duration.map(|duration| duration - seconds);
                (held.seconds, held.is_at_start) = (seconds.max(0.0), false);
                let is_due = self.now >= held.noted_at + NOTE_EVERY;
                if let Some(left) = left {
                    self.prepare_next(left / self.machine.rate())?;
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
            Report::Ended if held.phase == Phase::Ready => self.ended(number),
            _ => Ok(()),
        }
    }

    /// The place it was loaded at was chosen before anybody knew where the audio ends.
    fn correct_start(&mut self) -> Result<()> {
        let Some(held) = &mut self.machine.held else { return Ok(()) };
        let starts_from_saved = std::mem::take(&mut held.is_from_saved);
        let Some(duration) = held.sound.as_ref().and_then(|sound| sound.duration) else { return Ok(()) };
        if starts_from_saved && held.seconds > 0.0 && held.seconds >= duration - END {
            // It was heard to its end, so it starts over. That is no move to note.
            (held.noted_seconds, held.is_at_start) = (0.0, !held.wants);
            self.seek_sound(0.0);
        } else if held.seconds > duration {
            let (rests, has_played) = (held.rests_finished, held.has_played);
            let was_noted = held.noted_seconds == held.seconds;
            self.seek_sound(duration);
            if let Some(held) = self.machine.held.as_mut().filter(|_| rests) {
                (held.phase, held.rests_finished) = (Phase::Finished, true);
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
        let duration = held.sound.as_ref().and_then(|sound| sound.duration);
        held.seconds = duration.unwrap_or(held.seconds);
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

    fn fail(&mut self, reason: FailedFor) {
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
    fn close(&mut self) -> Result<()> {
        self.pause()?;
        self.note(&[Progress::Playing { entry: None }])?;
        self.let_go();
        self.open_last_reader()
    }

    /// The player holds nothing any more.
    fn let_go(&mut self) {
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
            reader.rest(&held.track, held.sound.as_ref().map(|_| held.seconds));
        }
    }

    fn entry_is_gone(&mut self) -> Result<()> {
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
        if let Some((entry, file)) = self.wanted_next()? {
            let number = self.command(Action::Prepare { file: file.clone() });
            self.machine.prepared.next = Some(Prepared { number, entry, file, has_failed: false });
        }
        Ok(())
    }

    /// The chapter that would play after this one, and its file.
    fn wanted_next(&self) -> Result<Option<(Uuid, PathBuf)>> {
        let Some(held) = self.machine.held.as_ref().filter(|held| held.track.in_book && held.track.plays_on) else {
            return Ok(None);
        };
        let queue = self.library.queue(held.track.folder)?;
        let next = next(&queue, held.track.id, Direction::Forward, true, &HashSet::new());
        Ok(next.and_then(|item| Some((item.id, item.file.clone()?))))
    }

    /// The number of the chapter that was prepared, if it is this one.
    fn take_prepared(&mut self, entry: Uuid, file: &PathBuf, wants: bool) -> Option<u64> {
        let next = self.machine.prepared.next.as_ref()?;
        if wants && next.entry == entry && next.file == *file && !next.has_failed {
            let number = next.number;
            self.machine.prepared = Preparation::default();
            return Some(number);
        }
        self.drop_prepared();
        None
    }

    fn drop_prepared(&mut self) {
        if std::mem::take(&mut self.machine.prepared).next.is_some() {
            self.command(Action::DropPrepared);
        }
    }

    // What the library is told.

    /// Notes where the sound is, when it moved since. `moves_book`: also the place of the book, by default while it plays.
    fn save(&mut self, is_forced: bool, moves_book: Option<bool>) -> Result<()> {
        let Some(held) = &mut self.machine.held else { return Ok(()) };
        let Some(sound) = &held.sound else { return Ok(()) };
        // Playing, the user has left what was only opened.
        let has_moved = (held.seconds - held.noted_seconds).abs() > ROUNDING && (held.wants || !held.is_opened);
        let Some(audio) = held.track.audio_hash.clone().filter(|_| is_forced || has_moved) else { return Ok(()) };
        let moves_book = moves_book.unwrap_or(held.wants);
        let listened = Progress::Listened {
            entry: held.track.id,
            audio,
            seconds: held.seconds,
            duration: sound.duration,
            moves_book,
        };
        let Place { entry, offset, text } = held.place();
        if !self.note(&[listened])? && moves_book {
            // The library has other audio already. There these seconds are a place in the text.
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
        let is_new = held.opened_at.take().is_some();
        let progress =
            if is_new { Progress::Read { entry, offset, text } } else { Progress::CameTo { entry, offset, text } };
        self.note(&[progress])?;
        self.remember(is_new, true)
    }
}

// Readers.
impl Turn<'_> {
    fn read(&mut self, id: ReaderId, event: ReaderEvent) -> Result<()> {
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
    fn open_last_reader(&mut self) -> Result<()> {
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

    fn read_in(&mut self, id: ReaderId, place: Place, is_named: bool, is_reading: bool) -> Result<()> {
        let Some(track) = self.library.track(place.entry)? else { return Ok(()) };
        let (plays, is_awaited) = (self.plays(&track), self.is_awaited(&track));
        let Some(reader) = self.machine.reader(id) else { return Ok(()) };
        reader.at = Some(place.entry);
        if plays && reader.is_away {
            // Its place is still the one before the link.
            return Ok(());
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
                (held.opened_at, held.was_tapped) = (None, false);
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
        let moved = leads && self.move_sound_to(&track, place.offset, is_named, None)?;
        if moved {
            self.forget_moves();
        }
        if !is_reading {
            if moved {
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
                    // The audio cannot say where in the rest of the text the user is.
                    self.note(&[read])?;
                    self.is_noted();
                    return self.remember(true, true);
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
            held.opened_at = None;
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
        } else {
            if self.machine.held.as_ref().is_none_or(|held| held.track.id != track.id) {
                self.load(track.id, None, false)?;
            }
            let read = Progress::Read { entry: place.entry, offset: place.offset, text: place.text.clone() };
            self.note(&[read])?;
            self.remember(true, true)?;
            if let Some(held) = &mut self.machine.held {
                (held.opened_at, held.was_tapped) = (None, true);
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
    fn rest_reader(&mut self, id: ReaderId, is_saved: bool) -> Result<()> {
        let Some(reader) = self.machine.reader(id) else { return Ok(()) };
        let Some(track) = self.library.track(reader.place.entry)? else { return Ok(()) };
        let is_at_place = track.at.place.is_some_and(|(offset, _)| offset == reader.place.offset);
        reader.rest(&track, track.start.filter(|_| is_saved || is_at_place));
        Ok(())
    }
}

// What changed in the library, here or by another device.
impl Turn<'_> {
    fn library_changed(&mut self, changes: &Changes) -> Result<()> {
        self.machine.around = None;
        self.held_changed()?;
        let is_touched = |entry: &Uuid| changes.entries.contains(entry) || changes.places.contains(entry);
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
        let wanted = if self.machine.prepared.is_checked { self.wanted_next()? } else { None };
        let prepared = self.machine.prepared.next.as_ref().map(|next| (next.entry, next.file.clone()));
        if prepared != wanted {
            self.drop_prepared();
        }
        Ok(())
    }

    /// The library can have other audio or another text of the held entry before the player is told. The words of the one mean
    /// nothing in the other, so the player gets it first.
    fn catch_up(&mut self, track: &Track) -> Result<()> {
        let is_behind = self.machine.held.as_ref().is_some_and(|Held { track: held, .. }| {
            held.id == track.id
                && (&held.audio, &held.audio_hash, &held.text) != (&track.audio, &track.audio_hash, &track.text)
        });
        if is_behind { self.held_changed() } else { Ok(()) }
    }

    fn held_changed(&mut self) -> Result<()> {
        let Some(held) = &mut self.machine.held else { return Ok(()) };
        let Some(new) = self.library.track(held.track.id)? else { return self.entry_is_gone() };
        let known_book = held.known.book;
        if (&held.track.audio, &held.track.audio_hash) != (&new.audio, &new.audio_hash) {
            self.audio_changed(new)?;
            // Loading takes the place of the book for known. One that came with the audio is still to be taken.
            if let Some(held) = self.machine.held.as_mut().filter(|held| !held.wants) {
                held.known.book = known_book;
            }
        } else {
            if held.track.text != new.text {
                held.opened_at = None;
            }
            held.track = new;
        }
        self.take_arrived_place()?;
        self.take_arrived_book_place()
    }

    fn audio_changed(&mut self, new: Track) -> Result<()> {
        let Some(held) = &self.machine.held else { return Ok(()) };
        let id = new.id;
        let has_moved = (held.seconds - held.noted_seconds).abs() > ROUNDING;
        if held.wants && held.sound.is_some() && (has_moved || held.known != new.at) {
            // What was heard of the old audio since the last note is a place in the text. It is also later than one that
            // came from another device with the new audio.
            let Place { entry, offset, text } = held.place();
            self.note(&[Progress::Read { entry, offset, text }])?;
        }
        let Some(held) = &mut self.machine.held else { return Ok(()) };
        if new.file().is_some() {
            let was_waiting = held.phase == Phase::Waiting;
            let at = self.audio_start(&new);
            let was_opened = at.is_some() && !self.machine.held.as_ref().is_some_and(|held| held.was_tapped);
            self.load(id, at, false)?;
            if was_opened {
                self.wait_to_note();
            }
            return if was_waiting { self.awaited_came() } else { Ok(()) };
        }
        if held.phase == Phase::Waiting {
            // It has no audio to lose.
            if held.track.text != new.text {
                held.opened_at = None;
            }
            held.track = new;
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
    fn take_arrived_place(&mut self) -> Result<()> {
        let Some(held) = self.machine.held.as_mut().filter(|held| !held.wants) else { return Ok(()) };
        let at = held.track.at.clone();
        if (&held.known.place, &held.known.listened_at) == (&at.place, &at.listened_at) {
            return Ok(());
        }
        let is_new_place = held.known.place != at.place;
        (held.known.place, held.known.listened_at) = (at.place, at.listened_at);
        if held.phase == Phase::Waiting && is_new_place && at.place.is_some() {
            (held.opened_at, held.was_tapped) = (None, false);
            self.follow_arrival();
        } else if held.sound.is_some() {
            let start = held.track.start.unwrap_or(0.0);
            if (start - held.seconds).abs() > ROUNDING {
                self.move_sound(start);
                self.is_noted();
                self.follow_arrival();
            }
        }
        Ok(())
    }

    /// The same for the place in the book, which can be in another chapter. The end of a chapter is where listening ended
    /// there, and no place to play from.
    fn take_arrived_book_place(&mut self) -> Result<()> {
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
        let exact = track.start.filter(|_| is_at_place);
        if !self.move_sound_to(&track, place.offset, false, exact)? {
            return Ok(());
        }
        self.is_noted();
        self.forget_moves();
        if let Some(held) = self.machine.held.as_mut().filter(|held| held.sound.is_none()) {
            // It is the saved place of a chapter without audio, or of its book.
            held.was_tapped = false;
        }
        if track.id != id {
            self.note_opened()?;
        }
        self.follow_arrival();
        Ok(())
    }

    /// The device it came from noted it.
    fn is_noted(&mut self) {
        if let Some(held) = &mut self.machine.held {
            (held.noted_seconds, held.is_opened) = (held.seconds, false);
        }
    }

    /// The open texts go there too.
    fn follow_arrival(&mut self) {
        self.follow(Source::System, false);
        self.go(Source::System);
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

    fn shown(&self, (can_go_previous, can_go_next): (bool, bool)) -> Shown {
        let machine = &*self.machine;
        let rate = machine.rate();
        let around = (can_go_previous, can_go_next);
        let readers = machine.readers.iter().map(|reader| self.shown_reader(reader, around)).collect();
        let Some(held) = &machine.held else { return Shown { rate, readers, ..Shown::default() } };
        let state = match held.phase {
            Phase::Loading if held.wants => State::Preparing,
            Phase::Ready if held.wants => State::Playing,
            Phase::Loading | Phase::Ready => State::Paused,
            Phase::Finished => State::Finished,
            Phase::Waiting => State::Waiting(match held.track.audio {
                TrackAudio::Freed => Waiting::Freed,
                TrackAudio::Missing | TrackAudio::Lost => Waiting::Missing,
                _ if held.track.audio_source == AudioSource::Speech => Waiting::Speech,
                _ => Waiting::File,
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
            can_seek: held.sound.is_some(),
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
            has_audio: held.map_or(reader.length.is_some(), |held| held.sound.is_some()),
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
