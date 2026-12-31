//! The player for the apps. The types are those of `koro-playback`, declared again as they are there: a field that differs
//! does not compile. Many have another name here, since SwiftUI, Compose and Media3 have a `Button`, a `State` or a
//! `Player` too. docs/phase-3.md says what every event and command means.

use std::path::PathBuf;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Instant;

use koro_book::TextIdentity;
use koro_library::{Changes, Speech, Uuid};
use koro_playback::{
    Action, Answer, Button, Command, Direction, Event, Failure, Go, Machine, Place, Question, ReaderEvent, Report,
    Shown, ShownReader, Source, Speeches, SpokenWord, State, Target, Waiting,
};
use koro_work::SpeechEngine;

use crate::CoreError;
use crate::library::{KoroLibrary, LibraryError};
use crate::speech::{KoroModels, SpeechSound};

/// What plays: one for a library, for as long as the app has it open. It starts no thread and calls nothing back.
///
/// Not `Player`: Media3 has one.
#[derive(uniffi::Object)]
pub struct KoroPlayer {
    library: Arc<KoroLibrary>,
    machine: Mutex<Machine>,
    /// Those of the machine, which can be busy with the library while sound is taken.
    speeches: Arc<Speeches>,
    engine: Arc<SpeechEngine>,
    /// The machine counts the time from here.
    began: Instant,
    /// How many changes the library had stored when the app was told of a failure last. While it stores none, the next
    /// failure is of the same row.
    told_at: Mutex<Option<u64>>,
}

#[uniffi::export]
impl KoroPlayer {
    #[uniffi::constructor]
    pub fn new(library: Arc<KoroLibrary>, models: Arc<KoroModels>) -> Self {
        Self::with(library, models.0.engines(), models.0.engine().clone())
    }

    /// Takes one event after the other, in the order they happened: on a queue of its own, away from the main thread. It
    /// reads the library and never writes, so no change holds it up. The commands are carried out in their order, and
    /// those of an earlier answer first.
    pub fn handle(&self, event: Event) -> Answer {
        let mut machine = self.machine.lock().unwrap_or_else(PoisonError::into_inner);
        // Once it is its turn, or the time could go back.
        let now = self.began.elapsed().as_millis() as u64;
        let answer = machine.handle(event, now, &self.library.0);
        self.engine.set_wanted(answer.wants_speech);
        self.engine.set_awaited(machine.awaited_file());
        answer
    }

    /// Stores where the user is, whenever an answer says so: on the queue where the app makes its changes, and before it
    /// is suspended or quits. When it fails the places stay noted for the next time, and only the first failure of a row
    /// is thrown: the user is told once.
    pub fn store(&self) -> Result<(), LibraryError> {
        // Before it: a change that is stored right after the failure ends the row.
        let stored = self.library.0.stored_changes();
        let Err(error) = self.library.0.store() else { return Ok(()) };
        let told_at = self.told_at.lock().unwrap_or_else(PoisonError::into_inner).replace(stored);
        if told_at == Some(stored) { Ok(()) } else { Err(error.into()) }
    }

    /// Carries out the command `Make` with this number, and returns when it is done or has ended. Then the app reports `Made`,
    /// or `MakeFailed` for an error. It takes seconds, the first time more, since it loads the model: on a thread for
    /// these calls alone, one after the other.
    pub fn make(&self, number: u64) -> Result<(), CoreError> {
        let Some(spoken) = self.speeches.made_by(number) else { return Ok(()) };
        Ok(self.engine.make(number, &spoken)?)
    }

    /// The sound of the `Speak` with this number: up to `count` samples from the sample `from` on, or from where the user is,
    /// which is how it begins after a `Speak` and a `Seek`. Never waits.
    pub fn take(&self, number: u64, from: Option<u64>, count: u32) -> SpeechSound {
        let Some(spoken) = self.speeches.of(number) else { return SpeechSound::End };
        let taken = spoken.buffer().take(from.map(|from| from as usize), count as usize);
        taken.into()
    }

    /// Frees the memory of the model, a minute after the last `make` returned. False while speech is wanted: the app asks
    /// again a minute later.
    pub fn unload_model(&self) -> bool {
        self.engine.unload()
    }
}

impl KoroPlayer {
    #[cfg(test)]
    pub(crate) fn engine(&self) -> Arc<SpeechEngine> {
        self.engine.clone()
    }

    pub(crate) fn with(library: Arc<KoroLibrary>, engines: Vec<String>, engine: Arc<SpeechEngine>) -> Self {
        let mut machine = Machine::new();
        // It holds nothing yet, so there is nothing to tell the app.
        machine.handle(Event::EnginesChanged(engines), 0, &library.0);
        Self {
            library,
            speeches: machine.speeches(),
            machine: Mutex::new(machine),
            engine,
            began: Instant::now(),
            told_at: Mutex::default(),
        }
    }
}

/// A place in the text of an entry, and the text it was made in.
#[uniffi::remote(Record)]
#[uniffi(name = "TextPlace")]
pub struct Place {
    pub entry: Uuid,
    pub offset: u32,
    pub text: TextIdentity,
}

/// Where a button is. A reader has an ID that the app gives it and never uses again.
#[uniffi::remote(Enum)]
#[uniffi(name = "ButtonSource")]
pub enum Source {
    Reader(u64),
    MiniPlayer,
    /// The lock screen, headphones, a media key.
    System,
}

#[uniffi::remote(Enum)]
#[uniffi(name = "PlayerEvent")]
pub enum Event {
    Button {
        from: Source,
        button: Button,
    },
    Reader {
        reader: u64,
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
    /// The engines that have a model here now, by the names their voices begin with: `phonon`. The player itself looks for
    /// them when it is made.
    EnginesChanged(Vec<String>),
    Launched,
    Quitting,
}

#[uniffi::remote(Enum)]
#[uniffi(name = "PlayerButton")]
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
    /// The answers to `Shown.question`.
    Confirm,
    Decline,
    /// Of the mini player: the sound ends and is forgotten.
    Close,
    SetRate(f64),
}

#[uniffi::remote(Enum)]
#[uniffi(name = "SeekTarget")]
pub enum Target {
    Seconds(f64),
    /// In the text that the reader shows. The entry can have another one since.
    Offset {
        offset: u32,
        text: TextIdentity,
    },
}

#[uniffi::remote(Enum)]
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
#[uniffi::remote(Enum)]
#[uniffi(name = "SoundReport")]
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
#[uniffi::remote(Record)]
#[uniffi(name = "PlayerCommand")]
pub struct Command {
    pub number: u64,
    pub action: Action,
}

#[uniffi::remote(Enum)]
#[uniffi(name = "PlayerAction")]
pub enum Action {
    /// Ends the sound before it, with all that it had begun. `prepared` is the number of the `Prepare` that is taken over.
    Load {
        file: PathBuf,
        start: f64,
        rate: f64,
        plays: bool,
        prepared: Option<u64>,
    },
    /// The same with speech.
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

#[uniffi::remote(Record)]
#[uniffi(name = "PlayerAnswer")]
pub struct Answer {
    /// In their order.
    pub commands: Vec<Command>,
    /// None when it is as before.
    pub shown: Option<Shown>,
    /// There is something to store: `KoroPlayer.store`, where the app makes its changes.
    pub stores: bool,
    /// Speech is made for the user, or will be soon. When that ends, call `KoroWork.work`.
    pub wants_speech: bool,
}

/// What the mini player, the readers and the lock screen show. They work out nothing themselves.
#[uniffi::remote(Record)]
#[uniffi(name = "PlayerShown")]
pub struct Shown {
    pub state: State,
    /// What the player holds; none when it is idle.
    pub entry: Option<Uuid>,
    pub title: String,
    pub folder: Option<Uuid>,
    /// The folder is a book, and the entry a chapter.
    pub in_book: bool,
    /// The user wants it to play: the button is Pause, also while it loads or waits.
    pub is_wanted: bool,
    /// It was never played, only opened: no mini player.
    pub is_preview: bool,
    /// The lock screen and the headphones have it: from the first Play on, until the player lets it go or fails. One that a launch
    /// brought back waits for its Play.
    pub is_offered: bool,
    pub seconds: f64,
    pub duration: Option<f64>,
    /// Of the entry, 0 to 1.
    pub share: f64,
    pub rate: f64,
    /// The word that is spoken, or where the sound rests.
    pub word: Option<SpokenWord>,
    /// To seconds: speech has only a text to move in.
    pub can_seek: bool,
    pub can_skip: bool,
    pub can_go_next: bool,
    pub can_go_previous: bool,
    pub question: Option<Question>,
    /// The title of an entry that was passed over, since its audio could not be played.
    pub skipped: Option<String>,
    pub readers: Vec<ShownReader>,
}

#[uniffi::remote(Enum)]
#[uniffi(name = "PlayerState")]
pub enum State {
    Idle,
    /// It plays once it is loaded.
    Preparing,
    Playing,
    Paused,
    Waiting(Waiting),
    /// The entry ended, and nothing follows.
    Finished,
    Failed(Failure),
}

/// What an entry without audio here waits for.
#[uniffi::remote(Enum)]
#[uniffi(name = "WaitingFor")]
pub enum Waiting {
    /// Nothing: there is no text to speak, such as in a chapter that is a picture.
    NoText,
    /// The model that speaks its voice.
    Model,
    /// The recording the user chose for it was not aligned yet: `KoroWork.align_to_listen`.
    File,
    /// Another device has it.
    Missing,
    /// The user freed its space.
    Freed,
}

#[uniffi::remote(Enum)]
#[uniffi(name = "PlayerFailure")]
pub enum Failure {
    /// There is no audio, or its file is gone.
    NoAudio,
    Unplayable,
    /// The library could not be read, and why.
    Library(String),
}

#[uniffi::remote(Record)]
pub struct SpokenWord {
    pub entry: Uuid,
    pub start: u32,
    pub end: u32,
    pub text: TextIdentity,
}

#[uniffi::remote(Enum)]
#[uniffi(name = "PlayDirection")]
pub enum Direction {
    Forward,
    Backward,
}

/// Whether to leave a chapter the user is in: the other one opens at its beginning.
#[uniffi::remote(Record)]
#[uniffi(name = "PlayerQuestion")]
pub struct Question {
    pub direction: Direction,
    /// Where it is asked.
    pub from: Source,
}

#[uniffi::remote(Record)]
pub struct ShownReader {
    pub reader: u64,
    /// The text goes with the spoken word, and with the entry when another one plays.
    pub follows: bool,
    /// It shows where a link led: the text stays there.
    pub is_away: bool,
    /// What its bar controls.
    pub entry: Uuid,
    /// The bar controls the sound, so its buttons are those of the sound.
    pub controls_sound: bool,
    /// The bar controls the sound, and the user wants that to play: the button is Pause.
    pub is_wanted: bool,
    /// There is audio to skip in and to show seconds of. Else the bar moves in the text.
    pub has_audio: bool,
    pub can_skip: bool,
    pub can_go_next: bool,
    pub can_go_previous: bool,
    pub seconds: f64,
    /// By the words of the audio, while that is not loaded.
    pub duration: Option<f64>,
    pub share: f64,
    /// Where the text goes with the sound: the spoken word, the last one in a silence, and one character where nothing was
    /// spoken yet. None when it stays.
    pub along: Option<SpokenWord>,
    /// Where the text has to go, when its number is another one than before.
    pub go: Option<Go>,
}

/// The paused sound was moved, by a button or from another device, or the slider of a text without audio.
#[uniffi::remote(Record)]
#[uniffi(name = "ReaderMove")]
pub struct Go {
    pub number: u64,
    pub place: Place,
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use koro_library::{FolderProperties, Library, Progress};
    use tempfile::TempDir;

    use super::*;

    struct Test {
        root: TempDir,
        player: KoroPlayer,
        entry: Uuid,
    }

    impl Test {
        fn new() -> Self {
            let root = tempfile::tempdir().unwrap();
            let library = Library::open(root.path()).unwrap();
            let new = FolderProperties { name: "Mine".into(), icon: "star".into(), continuous_playback: true };
            let folder = library.add_folder(new, None, None).unwrap();
            let entry = library.add_entry(folder, "One".into(), "alpha beta gamma delta", None).unwrap();
            let player =
                KoroPlayer::new(Arc::new(KoroLibrary(library)), Arc::new(KoroModels::new(root.path().join("Models"))));
            Self { root, player, entry }
        }

        fn library(&self) -> &Library {
            &self.player.library.0
        }

        fn read_to(&self, offset: u32) -> Answer {
            let place = Place { entry: self.entry, offset, text: self.library().entry(self.entry).unwrap().text };
            self.player.handle(Event::Reader { reader: 1, event: ReaderEvent::ReadTo(place) })
        }

        fn open(&self) {
            let place = Place { entry: self.entry, offset: 0, text: self.library().entry(self.entry).unwrap().text };
            let event = ReaderEvent::Opened { book: None, place, is_chosen: false };
            self.player.handle(Event::Reader { reader: 1, event });
        }

        /// Another process changes the store until it is dropped, so nothing can be stored.
        fn occupied(&self) -> rusqlite::Connection {
            let store = rusqlite::Connection::open(self.root.path().join("library.sqlite")).unwrap();
            store.execute_batch("BEGIN IMMEDIATE").unwrap();
            store
        }
    }

    #[test]
    fn an_event_waits_for_no_change() {
        let test = Test::new();
        test.open();
        let occupied = test.occupied();
        std::thread::scope(|scope| {
            assert!(test.read_to(6).stores);
            let storing = scope.spawn(|| test.player.store());
            std::thread::sleep(Duration::from_millis(50));
            let started = Instant::now();
            assert!(test.read_to(11).stores);
            assert!(!storing.is_finished(), "it still waits");
            assert!(started.elapsed() < Duration::from_secs(1));
            drop(occupied);
            storing.join().unwrap().unwrap();
        });
        // What was read while the place before was stored is not lost.
        test.player.store().unwrap();
        assert!(!test.library().has_notes());
        assert_eq!(test.library().entry(test.entry).unwrap().place, Some(11));
    }

    #[test]
    fn a_row_of_failures_is_told_once() {
        let test = Test::new();
        test.open();
        let store = rusqlite::Connection::open(test.root.path().join("library.sqlite")).unwrap();
        let fail = "CREATE TRIGGER full BEFORE UPDATE ON entries BEGIN SELECT RAISE(ABORT, 'full'); END";
        store.execute_batch(fail).unwrap();
        test.read_to(6);
        assert!(test.player.store().is_err());
        test.read_to(11);
        test.player.store().unwrap();
        assert!(test.library().has_notes(), "it is still not stored");

        // Another change stores the notes, so the next failure is a new one.
        store.execute_batch("DROP TRIGGER full").unwrap();
        test.library().set_finished(test.entry, true).unwrap();
        assert!(!test.library().has_notes());
        // Also when a place was noted while that change was made: the player never sees the library without notes.
        let text = test.library().entry(test.entry).unwrap().text;
        test.library().note(&[Progress::Read { entry: test.entry, offset: 14, text }]).unwrap();
        assert!(test.library().has_notes());
        store.execute_batch(fail).unwrap();
        test.read_to(17);
        assert!(test.player.store().is_err());
        store.execute_batch("DROP TRIGGER full").unwrap();
        test.player.store().unwrap();
        assert_eq!(test.library().entry(test.entry).unwrap().place, Some(17));
    }
}
