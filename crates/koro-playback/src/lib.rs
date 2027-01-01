//! Listening: a machine that takes one event after the other and answers with commands for the app and with what to show.
//! It has no threads, plays nothing and opens no file. docs/phase-3.md says what every event and command means.

mod machine;
mod next;
mod sentences;
mod shown;
mod speech;
#[cfg(test)]
mod tests;

use std::path::PathBuf;

use koro_book::TextIdentity;
use koro_library::{Changes, Library, Progress, QueueItem, Result, Speech, Track, Uuid, Whereabouts};

pub use machine::Machine;
pub use next::Direction;
pub use sentences::text_from;
pub use shown::{Failure, Go, Question, Shown, ShownReader, SpokenWord, State, Waiting};
pub use speech::{SAMPLE_RATE, SpeechBuffer, Speeches, Spoken, Stop, Taken};

/// What the machine asks of the library, and what it tells it. Nothing here waits for a change that is being made.
pub trait Shelf {
    fn track(&self, id: Uuid) -> Result<Option<Track>>;
    fn text(&self, id: Uuid) -> Result<Option<(TextIdentity, String)>>;
    fn whereabouts(&self, id: Uuid) -> Result<Option<Whereabouts>>;
    fn queue(&self, folder: Uuid) -> Result<Vec<QueueItem>>;
    fn playing_entry(&self) -> Result<Option<Uuid>>;
    fn note(&self, progress: &[Progress]) -> Result<()>;
    fn has_notes(&self) -> bool;
}

impl Shelf for Library {
    fn track(&self, id: Uuid) -> Result<Option<Track>> {
        self.track(id)
    }
    fn text(&self, id: Uuid) -> Result<Option<(TextIdentity, String)>> {
        self.text(id)
    }
    fn whereabouts(&self, id: Uuid) -> Result<Option<Whereabouts>> {
        self.whereabouts(id)
    }
    fn queue(&self, folder: Uuid) -> Result<Vec<QueueItem>> {
        self.queue(folder)
    }
    fn playing_entry(&self) -> Result<Option<Uuid>> {
        self.playing_entry()
    }
    fn note(&self, progress: &[Progress]) -> Result<()> {
        self.note(progress)
    }
    fn has_notes(&self) -> bool {
        self.has_notes()
    }
}

/// A place in the text of an entry, and the text it was made in.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Place {
    pub entry: Uuid,
    pub offset: u32,
    pub text: TextIdentity,
}

/// Names a reader. The app gives it and never uses it again.
pub type ReaderId = u64;

/// Where a button is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Source {
    Reader(ReaderId),
    MiniPlayer,
    /// The lock screen, headphones, a media key.
    System,
}

// One at a time is made and taken.
#[allow(clippy::large_enum_variant)]
#[derive(Debug, Clone, PartialEq)]
pub enum Event {
    Button {
        from: Source,
        button: Button,
    },
    Reader {
        reader: ReaderId,
        event: ReaderEvent,
    },
    /// About the command with this number.
    Sound {
        number: u64,
        report: Report,
    },
    InterruptionBegan,
    /// `resumes`: the system says that the sound may go on.
    InterruptionEnded {
        resumes: bool,
    },
    /// Headphones were pulled out.
    OutputLost,
    WentToBackground,
    CameToFront,
    LibraryChanged(Changes),
    /// The voice of the app, for texts outside books and books without one of their own.
    VoiceChosen(Speech),
    /// The engines that have a model here, by the names their voices begin with: `phonon`.
    EnginesChanged(Vec<String>),
    Launched,
    Quitting,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Button {
    Play,
    Pause,
    /// In `entry`, which the bar showed. When its reader has gone on to another one meanwhile, nothing moves.
    Seek {
        entry: Uuid,
        to: Target,
    },
    /// Seconds of the audio, back when negative.
    Skip(f64),
    Next,
    Previous,
    /// The answers to `Shown::question`.
    Confirm,
    Decline,
    /// Of the mini player: the sound ends and is forgotten.
    Close,
    SetRate(f64),
}

#[derive(Debug, Clone, PartialEq)]
pub enum Target {
    Seconds(f64),
    /// In the text that the reader shows. The entry can have another one since.
    Offset {
        offset: u32,
        text: TextIdentity,
    },
}

#[derive(Debug, Clone, PartialEq)]
pub enum ReaderEvent {
    /// `book` is the book the reader shows whole; without it the reader shows the entry of `place` alone. `is_chosen`: the
    /// user named the place, by a row of the contents or a note, and it is not where they were.
    Opened {
        book: Option<Uuid>,
        place: Place,
        is_chosen: bool,
    },
    Closed,
    /// It is in front again.
    Shown,
    /// The user scrolled there, and the text is still.
    ReadTo(Place),
    /// The user named a place in the open text, such as a note.
    PlaceChosen(Place),
    WordTapped(Place),
    /// The user opened a chapter, or a section of it, from the contents. That is no reading yet.
    ChapterOpened(Place),
    LinkFollowed,
    /// Back from where a link led, to this place in the text. The user has chosen it if they have read on since; else they
    /// never left it.
    WentBack(Place),
    /// Back to an intermediate link target after dismissal. Only reading on makes the return a chosen place.
    ReturnedToLink(Place),
}

/// What the app says of the sound, the audio session and a chapter that is prepared. Its number is that of the command it
/// is about, taken when the report is made: `Load` or `Speak` for the sound, `Seek`, `Prepare`, `Make` or `Activate`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Report {
    /// With its length in seconds, when that is known.
    Loaded(Option<f64>),
    /// Before `Loaded` it cannot be played, after it the sound broke off.
    Failed,
    Sought,
    Time(f64),
    /// Speech is not made as fast as it is heard, and all there was is played. The next `Time` ends that.
    RanDry,
    Ended,
    /// The call that makes speech has returned.
    Made,
    MakeFailed,
    Prepared,
    PrepareFailed,
    Activated,
    ActivationFailed,
}

/// Each has a higher number than those before it.
#[derive(Debug, Clone, PartialEq)]
pub struct Command {
    pub number: u64,
    pub action: Action,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Action {
    /// Ends the sound before it, with all that it had begun. `prepared` is the number of the `Prepare` that is taken over.
    Load {
        file: PathBuf,
        start: f64,
        rate: f64,
        plays: bool,
        prepared: Option<u64>,
    },
    /// The same with speech, which the player takes from `Speeches`.
    Speak {
        rate: f64,
        plays: bool,
    },
    /// The engine makes speech, in a call of its own.
    Make,
    Start,
    Stop,
    /// `plays`: the sound goes on, also when it had come to its end.
    Seek {
        seconds: f64,
        plays: bool,
    },
    SetRate(f64),
    Unload,
    /// The next chapter, before this one ends.
    Prepare {
        file: PathBuf,
    },
    DropPrepared,
    /// The audio session of iOS, the audio focus of Android.
    Activate,
    Deactivate,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Answer {
    /// In their order.
    pub commands: Vec<Command>,
    /// None when it is as before.
    pub shown: Option<Shown>,
    /// The library has notes to store: `Library::store`, where the app makes its changes.
    pub stores: bool,
    /// Speech is made for the user, or will be soon. When that ends, the work that waited for it goes on.
    pub wants_speech: bool,
}
