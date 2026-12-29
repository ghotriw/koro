//! The sound that the player gives to the apps, and the models and voices for them.

use std::path::PathBuf;
use std::sync::Arc;

use koro_playback::Taken;
use koro_work::{Download, ModelError, ModelState, Models, Pack, SpeechEngine, Voice};

/// The models on this device: one for the process, before the player.
///
/// The app loads the files that `load` tells of, gives each to `arrived`, and tells the player `EnginesChanged` with
/// `engines` when a model came or went.
#[derive(uniffi::Object)]
pub struct KoroModels(pub(crate) Models);

#[uniffi::export]
impl KoroModels {
    /// The folder does not have to be there. The system must not back it up.
    #[uniffi::constructor]
    pub fn new(folder: PathBuf) -> Self {
        let engine = Arc::new(SpeechEngine::of(folder.clone()));
        Self(Models::open(folder, Pack::all(), engine))
    }

    /// The names of the models this version of the app can load.
    pub fn names(&self) -> Vec<String> {
        self.0.packs().iter().map(|pack| pack.id.clone()).collect()
    }

    pub fn state(&self, name: String) -> Result<ModelState, ModelsError> {
        Ok(self.0.state(&name)?)
    }

    /// Begins to load a model or goes on: the files that are still missing. `free` is the space on the device in bytes.
    pub fn load(&self, name: String, free: u64) -> Result<Vec<Download>, ModelsError> {
        Ok(self.0.load(&name, free)?)
    }

    /// Takes a file that was loaded from `url`, wherever the system has put it. With the last one the model is there, which
    /// can wait for a call of `make`. It
    /// can be called before the callback of the system returns, and reads the file whole.
    pub fn arrived(&self, name: String, url: String, file: PathBuf) -> Result<(), ModelsError> {
        Ok(self.0.arrived(&name, &url, &file)?)
    }

    /// Deletes a model with all that was loaded of it.
    pub fn delete_model(&self, name: String) -> Result<(), ModelsError> {
        Ok(self.0.delete(&name)?)
    }

    /// The engines that can speak now.
    pub fn engines(&self) -> Vec<String> {
        self.0.engines()
    }

    /// Those that can be chosen, also before their model is here.
    pub fn voices(&self) -> Vec<Voice> {
        koro_work::voices(self.0.packs())
    }

    /// The speeds the engine of this voice can speak at.
    pub fn speeds(&self, voice: String) -> Vec<f64> {
        koro_speech::speeds(&voice)
    }
}

/// Why a model could not be loaded or deleted.
#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum ModelsError {
    /// Bytes that have to be free.
    #[error("not enough free space: {needed} bytes")]
    NoSpace { needed: u64 },
    /// The file came differently than it was published.
    #[error("a damaged file: {path}")]
    Damaged { path: String },
    /// Somebody listens to it.
    #[error("the model is in use")]
    InUse,
    #[error("{reason}")]
    Failed { reason: String },
}

impl From<ModelError> for ModelsError {
    fn from(error: ModelError) -> Self {
        match error {
            ModelError::NoSpace { needed } => Self::NoSpace { needed },
            ModelError::Damaged(path) => Self::Damaged { path },
            ModelError::InUse => Self::InUse,
            ModelError::Unknown(_) | ModelError::File(_) => Self::Failed { reason: error.to_string() },
        }
    }
}

#[uniffi::remote(Enum)]
pub enum ModelState {
    Missing { loaded: u64, size: u64 },
    Installed { size: u64, is_old: bool },
}

#[uniffi::remote(Record)]
#[uniffi(name = "ModelFile")]
pub struct Download {
    pub path: String,
    pub url: String,
    pub size: u64,
}

#[uniffi::remote(Record)]
pub struct Voice {
    pub id: String,
    pub name: String,
    pub locale: String,
    pub is_female: bool,
}

/// What `KoroPlayer.take` gives.
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum SpeechSound {
    /// Mono, 24 kHz, 32-bit floats, little-endian. `start` is the first sample, counted from that of the `Speak`.
    Samples { start: u64, samples: Vec<u8> },
    /// It is not made yet.
    NotYet,
    /// Nothing follows: the text is over, or the `Speak` has ended.
    End,
}

impl From<Taken> for SpeechSound {
    fn from(taken: Taken) -> Self {
        match taken {
            Taken::Sound { start, samples } => Self::Samples {
                start: start as u64,
                samples: samples.iter().flat_map(|sample| sample.to_le_bytes()).collect(),
            },
            Taken::NotYet => Self::NotYet,
            Taken::End => Self::End,
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::mpsc::{Receiver, Sender, channel};
    use std::thread;
    use std::time::Duration;

    use koro_library::{FolderProperties, Library};
    use koro_playback::{Action, Button, Command, Event, Place, ReaderEvent, Report, Source, State, Waiting};
    use koro_speech::{Error, Flow, Speaker, Speech, TimedWord, Unit};
    use koro_work::PackFile;
    use tempfile::TempDir;

    use super::*;
    use crate::library::KoroLibrary;
    use crate::player::KoroPlayer;

    const SECOND: usize = koro_playback::SAMPLE_RATE;
    const WAIT: Duration = Duration::from_secs(5);

    /// Speaks a word in a second, and ends a group with every sentence. The samples of a word are its number in the text.
    struct Fake {
        /// It fails at a text that begins with this.
        fails_at: Option<&'static str>,
        /// Before each word it says that it is there, and waits until it may go on.
        gate: Option<(Sender<()>, Receiver<()>)>,
        /// It fails after so many words of a call.
        fails_after: usize,
    }

    impl Speaker for Fake {
        fn speak(
            &mut self,
            text: &str,
            voice: &str,
            _: f64,
            give: &mut dyn FnMut(Speech) -> Flow,
        ) -> Result<(), Error> {
            assert_eq!(voice, "phonon:Teddy");
            if self.fails_at.is_some_and(|start| text.starts_with(start)) {
                return Err(Error::Phonon("it fails".into()));
            }
            let (mut words, mut offset) = (vec![], 0);
            for (index, word) in text.split_inclusive(' ').enumerate() {
                if let Some((there, goes_on)) = &self.gate {
                    there.send(()).unwrap();
                    goes_on.recv_timeout(WAIT).unwrap();
                }
                if index == self.fails_after {
                    return Err(Error::Phonon("it is refused".into()));
                }
                if give(Speech::Sound(&[index as f32; SECOND])).is_break() {
                    return Ok(());
                }
                let end_offset = offset + word.trim_end().len() as u32;
                let start = index as f64;
                words.push(TimedWord { start_offset: offset, end_offset, start, end: start + 1.0 });
                offset += word.len() as u32;
                if (word.ends_with(". ") || offset == text.len() as u32)
                    && give(Speech::Group { end: offset, words: std::mem::take(&mut words) }).is_break()
                {
                    return Ok(());
                }
            }
            Ok(())
        }
    }

    type Loading = Arc<Mutex<Option<(Unit, Sender<()>, Receiver<()>)>>>;

    struct Test {
        player: Arc<KoroPlayer>,
        place: Place,
        loads: Arc<AtomicUsize>,
        /// What each load was for.
        used: Arc<Mutex<Vec<Unit>>>,
        /// A load for this unit says that it began, and waits until it may go on.
        loading: Loading,
        _root: TempDir,
    }

    fn test(text: &str, speakers: Vec<Fake>) -> Test {
        test_on(&[Unit::Cpu], text, speakers)
    }

    /// The app, with an entry of this text open. Each load gives the next speaker.
    fn test_on(units: &'static [Unit], text: &str, speakers: Vec<Fake>) -> Test {
        let root = tempfile::tempdir().unwrap();
        let library = Library::open(root.path()).unwrap();
        let new = FolderProperties { name: "Mine".into(), icon: "star".into(), continuous_playback: true };
        let folder = library.add_folder(new, None, None).unwrap();
        let entry = library.add_entry(folder, "One".into(), text, None).unwrap();
        let place = Place { entry, offset: 0, text: library.entry(entry).unwrap().text };
        let loads = Arc::new(AtomicUsize::new(0));
        let used = Arc::new(Mutex::new(vec![]));
        let loading = Loading::default();
        let waits = loading.clone();
        let (count, speakers, uses) = (loads.clone(), Mutex::new(speakers), used.clone());
        let engine = SpeechEngine::new(units, move |name, unit| {
            uses.lock().unwrap().push(unit);
            if let Some((_, there, goes_on)) = waits.lock().unwrap().as_ref().filter(|waits| waits.0 == unit) {
                there.send(()).unwrap();
                goes_on.recv_timeout(WAIT).unwrap();
            }
            assert_eq!(name, "phonon");
            count.fetch_add(1, Ordering::Relaxed);
            Ok(Box::new(speakers.lock().unwrap().remove(0)))
        });
        let player = KoroPlayer::with(Arc::new(KoroLibrary(library)), vec!["phonon".into()], Arc::new(engine));
        let test = Test { player: Arc::new(player), place, loads, used, loading, _root: root };
        let event = ReaderEvent::Opened { book: None, place: test.place.clone(), is_chosen: false };
        test.player.handle(Event::Reader { reader: 1, event });
        test
    }

    fn speaks() -> Fake {
        Fake { fails_at: None, gate: None, fails_after: usize::MAX }
    }

    impl Test {
        fn press(&self, button: Button) -> Vec<Command> {
            self.player.handle(Event::Button { from: Source::Reader(1), button }).commands
        }

        fn play(&self) -> (u64, u64) {
            let commands = self.press(Button::Play);
            (number(&commands, |action| matches!(action, Action::Speak { .. })), make(&commands))
        }

        /// The app carries the command out and reports it.
        fn make(&self, number: u64) -> (bool, State) {
            let is_made = self.player.make(number).is_ok();
            let report = if is_made { Report::Made } else { Report::MakeFailed };
            let shown = self.player.handle(Event::Sound { number, report }).shown;
            (is_made, shown.map_or(State::Idle, |shown| shown.state))
        }

        /// The first of the samples, and how many there are.
        fn take(&self, number: u64, from: Option<u64>, count: usize) -> Option<(u64, f32, usize)> {
            match self.player.take(number, from, count as u32) {
                SpeechSound::Samples { start, samples } => {
                    Some((start, f32::from_le_bytes(samples[..4].try_into().unwrap()), samples.len() / 4))
                }
                _ => None,
            }
        }
    }

    fn number(commands: &[Command], fits: fn(&Action) -> bool) -> u64 {
        commands.iter().find(|command| fits(&command.action)).expect("it is commanded").number
    }

    fn make(commands: &[Command]) -> u64 {
        number(commands, |action| *action == Action::Make)
    }

    #[test]
    fn the_app_takes_what_the_engine_makes() {
        let test = test("Alpha beta. Gamma delta.", vec![speaks()]);
        let (speak, make) = test.play();
        assert_eq!(test.player.take(speak, None, 10), SpeechSound::NotYet);
        assert!(test.make(make).0);
        assert_eq!(test.take(speak, None, SECOND), Some((0, 0.0, SECOND)));
        let second = SECOND as u64;
        assert_eq!(test.take(speak, Some(second * 3), SECOND * 9), Some((second * 3, 3.0, SECOND)));
        assert_eq!(test.player.take(speak, Some(second * 4), 10), SpeechSound::End);
        // One that has ended gives nothing.
        assert_eq!(test.player.take(speak + 100, None, 10), SpeechSound::End);
    }

    #[test]
    fn a_word_is_heard_with_the_melody_of_its_sentence() {
        let test = test("Alpha beta. Gamma delta.", vec![speaks()]);
        let place = Place { offset: 18, ..test.place.clone() };
        let commands = test.player.handle(Event::Reader { reader: 1, event: ReaderEvent::WordTapped(place) }).commands;
        let speak = number(&commands, |action| matches!(action, Action::Speak { .. }));
        test.make(make(&commands));
        // It is the second word of what was made.
        assert_eq!(test.take(speak, None, 10), Some((SECOND as u64, 1.0, 10)));
    }

    #[test]
    fn a_pause_ends_the_call_at_once_and_sound_is_taken_meanwhile() {
        let ((there, is_there), (go_on, goes_on)) = (channel(), channel());
        let gate = Some((there, goes_on));
        let test = test("Alpha beta. Gamma delta.", vec![Fake { fails_at: None, gate, fails_after: usize::MAX }]);
        let (speak, first) = test.play();
        let player = test.player.clone();
        let making = thread::spawn(move || player.make(first));
        for _ in 0..3 {
            is_there.recv_timeout(WAIT).unwrap();
            go_on.send(()).unwrap();
        }
        // Three words are made, and it is about to speak the fourth.
        is_there.recv_timeout(WAIT).unwrap();
        assert_eq!(test.take(speak, None, SECOND * 9), Some((0, 0.0, SECOND * 3)));
        assert!(!test.player.unload_model(), "it is wanted");
        test.press(Button::Pause);
        assert_eq!(test.take(speak, None, SECOND * 9), Some((0, 0.0, SECOND * 2)));
        assert!(!test.player.unload_model(), "it still speaks");
        go_on.send(()).unwrap();
        making.join().unwrap().unwrap();
        assert_eq!(test.take(speak, None, SECOND * 9), Some((0, 0.0, SECOND * 2)));

        // It goes on where the last sentence ended, with the same engine.
        let second = make(&test.press(Button::Play));
        assert_ne!(first, second);
        let player = test.player.clone();
        let making = thread::spawn(move || player.make(second));
        for _ in 0..2 {
            is_there.recv_timeout(WAIT).unwrap();
            go_on.send(()).unwrap();
        }
        making.join().unwrap().unwrap();
        assert_eq!(test.take(speak, None, SECOND * 9), Some((0, 0.0, SECOND * 4)));
        assert_eq!(test.loads.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn a_jump_ends_the_call_at_once() {
        let ((there, is_there), (go_on, goes_on)) = (channel(), channel());
        let gate = Some((there, goes_on));
        let test = test(
            "Alpha beta. Gamma delta. Epsilon zeta.",
            vec![Fake { fails_at: None, gate, fails_after: usize::MAX }],
        );
        let (_, first) = test.play();
        let player = test.player.clone();
        let making = thread::spawn(move || player.make(first));
        is_there.recv_timeout(WAIT).unwrap();
        let place = Place { offset: 25, ..test.place.clone() };
        let commands = test.player.handle(Event::Reader { reader: 1, event: ReaderEvent::WordTapped(place) }).commands;
        go_on.send(()).unwrap();
        // It does not come to the next word.
        making.join().unwrap().unwrap();
        assert!(is_there.try_recv().is_err());
        assert_ne!(make(&commands), first);
    }

    #[test]
    fn a_command_that_has_ended_loads_nothing() {
        let test = test("Alpha beta.", vec![speaks()]);
        let (_, make) = test.play();
        test.press(Button::Pause);
        assert!(test.player.make(make).is_ok());
        assert_eq!(test.loads.load(Ordering::Relaxed), 0);
    }

    #[test]
    fn an_engine_that_failed_is_loaded_again() {
        let broken = Fake { fails_at: Some("Alpha"), gate: None, fails_after: usize::MAX };
        let test = test("Alpha beta.", vec![broken, speaks()]);
        let (_, make) = test.play();
        let (is_made, state) = test.make(make);
        assert!(!is_made && matches!(state, State::Failed(_)), "{state:?}");
        let (speak, make) = test.play();
        assert!(test.make(make).0);
        assert_eq!(test.take(speak, None, 10), Some((0, 0.0, 10)));
        assert_eq!(test.loads.load(Ordering::Relaxed), 2);
    }

    const BOTH: &[Unit] = &[Unit::NeuralEngine, Unit::Cpu];

    /// The system can refuse the Neural Engine to an app in the background.
    #[test]
    fn where_the_neural_engine_is_refused_the_cpu_goes_on() {
        let refused = Fake { fails_at: None, gate: None, fails_after: 3 };
        let test = test_on(BOTH, "Alpha beta. Gamma delta.", vec![refused, speaks(), speaks()]);
        let (speak, first) = test.play();
        assert!(test.make(first).0);
        // Two words of the first engine, and the second sentence of the other one, once.
        let second = SECOND as u64;
        let heard = (0..4).map(|at| test.take(speak, Some(second * at), SECOND).unwrap().1).collect::<Vec<_>>();
        assert_eq!(heard, [0.0, 1.0, 0.0, 1.0]);
        assert_eq!(test.player.take(speak, Some(second * 4), 10), SpeechSound::End);
        // It stays there, also when the model is loaded anew.
        test.press(Button::Pause);
        assert!(test.player.unload_model());
        test.player.handle(Event::VoiceChosen(koro_library::Speech { voice: "phonon:Teddy".into(), speed: 1.2 }));
        let (_, next) = test.play();
        assert!(test.make(next).0);
        assert_eq!(*test.used.lock().unwrap(), [Unit::NeuralEngine, Unit::Cpu, Unit::Cpu]);
    }

    /// Then it is not the unit that is wrong.
    #[test]
    fn what_fails_on_both_is_said_and_tried_on_both_again() {
        let broken = || Fake { fails_at: Some("Alpha"), gate: None, fails_after: usize::MAX };
        let test = test_on(BOTH, "Alpha beta.", vec![broken(), broken(), speaks()]);
        let (_, make) = test.play();
        let (is_made, state) = test.make(make);
        assert!(!is_made && matches!(state, State::Failed(_)), "{state:?}");
        let (_, make) = test.play();
        assert!(test.make(make).0);
        assert_eq!(*test.used.lock().unwrap(), [Unit::NeuralEngine, Unit::Cpu, Unit::NeuralEngine]);
    }

    #[test]
    fn a_command_that_ended_is_not_taken_over() {
        let ((there, is_there), (go_on, goes_on)) = (channel(), channel());
        let refused = Fake { fails_at: None, gate: Some((there, goes_on)), fails_after: 0 };
        let test = test_on(BOTH, "Alpha beta.", vec![refused]);
        let (_, first) = test.play();
        let player = test.player.clone();
        let making = thread::spawn(move || player.make(first));
        is_there.recv_timeout(WAIT).unwrap();
        test.press(Button::Pause);
        go_on.send(()).unwrap();
        assert!(making.join().unwrap().is_err(), "it has to fail");
        assert_eq!(*test.used.lock().unwrap(), [Unit::NeuralEngine]);
    }

    /// Nothing says then that the CPU can speak what the Neural Engine could not.
    #[test]
    fn a_pause_while_the_cpu_is_loaded_decides_nothing() {
        let refused = Fake { fails_at: None, gate: None, fails_after: 0 };
        let test = test_on(BOTH, "Alpha beta.", vec![refused, speaks(), speaks()]);
        let ((there, is_there), (go_on, goes_on)) = (channel(), channel());
        *test.loading.lock().unwrap() = Some((Unit::Cpu, there, goes_on));
        let (_, first) = test.play();
        let player = test.player.clone();
        let making = thread::spawn(move || player.make(first));
        is_there.recv_timeout(WAIT).unwrap();
        test.press(Button::Pause);
        go_on.send(()).unwrap();
        making.join().unwrap().unwrap();
        *test.loading.lock().unwrap() = None;
        let second = make(&test.press(Button::Play));
        assert!(test.make(second).0);
        assert_eq!(*test.used.lock().unwrap(), [Unit::NeuralEngine, Unit::Cpu, Unit::NeuralEngine]);
    }

    #[test]
    fn a_model_that_nobody_wants_goes_and_comes_back() {
        let test = test("Alpha beta. Gamma delta.", vec![speaks(), speaks()]);
        let (_, first) = test.play();
        test.make(first);
        assert!(!test.player.unload_model(), "it plays, and another chapter can follow");
        test.press(Button::Pause);
        assert!(test.player.unload_model() && test.player.unload_model());
        // What is made stays.
        assert!(!test.press(Button::Play).iter().any(|command| command.action == Action::Make));
        test.press(Button::Pause);
        test.player.handle(Event::VoiceChosen(koro_library::Speech { voice: "phonon:Teddy".into(), speed: 1.2 }));
        let (speak, second) = test.play();
        assert!(test.make(second).0);
        assert_eq!(test.take(speak, None, 10), Some((0, 0.0, 10)));
        assert_eq!(test.loads.load(Ordering::Relaxed), 2);
    }

    #[test]
    fn a_new_model_waits_for_the_engine_and_takes_its_place() {
        let (there, is_there) = channel();
        let (go_on, goes_on) = channel();
        let slow = Fake { fails_at: None, gate: Some((there, goes_on)), fails_after: usize::MAX };
        let test = test("Alpha beta. Gamma delta.", vec![slow, speaks()]);
        let folder = test._root.path().join("Models");
        std::fs::create_dir_all(folder.join("phonon")).unwrap();
        std::fs::write(folder.join("phonon/old"), "").unwrap();
        let file = PackFile { path: "new".into(), size: 1, sha256: koro_book::sha256_hex(b"a") };
        let pack = Pack {
            id: "phonon".into(),
            version: "two".into(),
            repository: "koro/model".into(),
            revision: "0".repeat(40),
            unpacked: 0,
            files: vec![file],
        };
        let models = KoroModels(Models::open(folder.clone(), vec![pack], test.player.engine()));
        let url = models.load("phonon".into(), 1000).unwrap().remove(0).url;
        let loaded = test._root.path().join("loaded");
        std::fs::write(&loaded, "a").unwrap();

        let (_, first) = test.play();
        thread::scope(|scope| {
            let making = scope.spawn(|| test.make(first).0);
            is_there.recv_timeout(WAIT).unwrap();
            let arriving = scope.spawn(|| models.arrived("phonon".into(), url, loaded).unwrap());
            thread::sleep(Duration::from_millis(100));
            assert!(folder.join("phonon/old").exists() && !arriving.is_finished(), "the engine reads the old files");
            for word in 0..4 {
                go_on.send(()).unwrap();
                if word < 3 {
                    is_there.recv_timeout(WAIT).unwrap();
                }
            }
            assert!(making.join().unwrap());
            arriving.join().unwrap();
        });
        assert!(folder.join("phonon/new").exists() && !folder.join("phonon/old").exists());

        test.press(Button::Pause);
        test.player.handle(Event::VoiceChosen(koro_library::Speech { voice: "phonon:Teddy".into(), speed: 1.2 }));
        let (_, second) = test.play();
        assert!(test.make(second).0);
        assert_eq!(test.loads.load(Ordering::Relaxed), 2);
    }

    #[test]
    fn a_model_is_found_in_its_folder() {
        let root = tempfile::tempdir().unwrap();
        let library = Library::open(&root.path().join("library")).unwrap();
        let new = FolderProperties { name: "Mine".into(), icon: "star".into(), continuous_playback: true };
        let folder = library.add_folder(new, None, None).unwrap();
        let entry = library.add_entry(folder, "One".into(), "Alpha beta.", None).unwrap();
        let place = Place { entry, offset: 0, text: library.entry(entry).unwrap().text };
        let (library, models) = (Arc::new(KoroLibrary(library)), root.path().join("Models"));
        for (is_there, expected) in [(false, State::Waiting(Waiting::Model)), (true, State::Preparing)] {
            if is_there {
                std::fs::create_dir_all(models.join("phonon")).unwrap();
            }
            let player = KoroPlayer::new(library.clone(), Arc::new(KoroModels::new(models.clone())));
            let event = ReaderEvent::Opened { book: None, place: place.clone(), is_chosen: false };
            player.handle(Event::Reader { reader: 1, event });
            let answer = player.handle(Event::Button { from: Source::Reader(1), button: Button::Play });
            assert_eq!(answer.shown.unwrap().state, expected);
            if is_there {
                // It is no model, and that is a failure and no crash.
                assert!(matches!(player.make(make(&answer.commands)), Err(crate::CoreError::Failed { .. })));
            }
        }
    }
}
