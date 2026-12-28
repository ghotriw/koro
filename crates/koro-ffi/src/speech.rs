//! The engine that speaks for the player, and the sound it gives to the apps.

use std::ops::ControlFlow;
use std::path::PathBuf;
use std::sync::{Mutex, PoisonError, TryLockError};

use koro_playback::{Spoken, Stop, Taken};
use koro_speech::{Error, Phonon, Speaker, Speech};

// The buffer counts the samples of the engine.
const _: () = assert!(koro_playback::SAMPLE_RATE == koro_speech::SAMPLE_RATE as usize);

/// The engines there are, by the names their voices begin with. The model of each is in a folder of that name.
const ENGINES: [&str; 1] = ["phonon"];

type Load = Box<dyn Fn(&str) -> Result<Box<dyn Speaker>, Error> + Send + Sync>;

/// One engine at a time, which is loaded when it is needed first.
pub(crate) struct SpeechEngine {
    load: Load,
    /// With its name. A call takes it out, so one that breaks off or fails leaves none, and the next one loads it anew.
    loaded: Mutex<Option<(String, Box<dyn Speaker>)>>,
}

impl SpeechEngine {
    pub(crate) fn new(load: impl Fn(&str) -> Result<Box<dyn Speaker>, Error> + Send + Sync + 'static) -> Self {
        Self { load: Box::new(load), loaded: Mutex::default() }
    }

    /// With the models in the folder `models`.
    pub(crate) fn of(models: PathBuf) -> Self {
        Self::new(move |name| match name {
            "phonon" => Ok(Box::new(Phonon::load(&models.join(name))?)),
            _ => Err(Error::Voice(name.into())),
        })
    }

    /// Speaks what the command `number` is for into its buffer, until enough is there, the text is over or the command has
    /// ended. One call waits for the other.
    pub(crate) fn make(&self, number: u64, spoken: &Spoken) -> Result<(), Error> {
        let mut loaded = self.loaded.lock().unwrap_or_else(PoisonError::into_inner);
        if spoken.text_for(number).is_none() {
            return Ok(());
        }
        let voice = &spoken.speech.voice;
        let name = voice.split(':').next().unwrap_or_default();
        let mut speaker = match loaded.take() {
            Some((other, speaker)) if other == name => speaker,
            other => {
                // Never two in memory.
                drop(other);
                (self.load)(name)?
            }
        };
        // Loading takes seconds, and the command can have ended meanwhile.
        if let Some(text) = spoken.text_for(number) {
            speaker.speak(text, voice, spoken.speech.speed, &mut |given| flow(give(number, spoken, given)))?;
        }
        *loaded = Some((name.into(), speaker));
        Ok(())
    }

    /// Lets the model go. False while it speaks.
    pub(crate) fn unload(&self) -> bool {
        match self.loaded.try_lock() {
            Ok(mut loaded) => *loaded = None,
            Err(TryLockError::Poisoned(loaded)) => *loaded.into_inner() = None,
            Err(TryLockError::WouldBlock) => return false,
        }
        true
    }
}

fn give(number: u64, spoken: &Spoken, given: Speech) -> Result<(), Stop> {
    match given {
        Speech::Sound(samples) => spoken.buffer().add(number, samples),
        Speech::Group { end, words } => spoken.buffer().complete(number, end, words),
    }
}

fn flow(result: Result<(), Stop>) -> ControlFlow<()> {
    if result.is_ok() { ControlFlow::Continue(()) } else { ControlFlow::Break(()) }
}

/// The engines that have a model in the folder `models`.
pub(crate) fn engines(models: &std::path::Path) -> Vec<String> {
    ENGINES.iter().filter(|name| models.join(name).is_dir()).map(|name| name.to_string()).collect()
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
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::mpsc::{Receiver, Sender, channel};
    use std::thread;
    use std::time::Duration;

    use koro_library::{FolderProperties, Library};
    use koro_playback::{Action, Button, Command, Event, Place, ReaderEvent, Report, Source, State, Waiting};
    use koro_speech::{Flow, TimedWord};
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

    struct Test {
        player: Arc<KoroPlayer>,
        place: Place,
        loads: Arc<AtomicUsize>,
        _root: TempDir,
    }

    /// The app, with an entry of this text open. Each load gives the next speaker.
    fn test(text: &str, speakers: Vec<Fake>) -> Test {
        let root = tempfile::tempdir().unwrap();
        let library = Library::open(root.path()).unwrap();
        let new = FolderProperties { name: "Mine".into(), icon: "star".into(), continuous_playback: true };
        let folder = library.add_folder(new, None, None).unwrap();
        let entry = library.add_entry(folder, "One".into(), text).unwrap();
        let place = Place { entry, offset: 0, text: library.entry(entry).unwrap().text };
        let loads = Arc::new(AtomicUsize::new(0));
        let (count, speakers) = (loads.clone(), Mutex::new(speakers));
        let engine = SpeechEngine::new(move |name| {
            assert_eq!(name, "phonon");
            count.fetch_add(1, Ordering::Relaxed);
            Ok(Box::new(speakers.lock().unwrap().remove(0)))
        });
        let player = KoroPlayer::with(Arc::new(KoroLibrary(library)), vec!["phonon".into()], engine);
        let test = Test { player: Arc::new(player), place, loads, _root: root };
        let event = ReaderEvent::Opened { book: None, place: test.place.clone(), is_chosen: false };
        test.player.handle(Event::Reader { reader: 1, event });
        test
    }

    fn speaks() -> Fake {
        Fake { fails_at: None, gate: None }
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
        let test = test("Alpha beta. Gamma delta.", vec![Fake { fails_at: None, gate }]);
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
        let test = test("Alpha beta. Gamma delta. Epsilon zeta.", vec![Fake { fails_at: None, gate }]);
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
        let broken = Fake { fails_at: Some("Alpha"), gate: None };
        let test = test("Alpha beta.", vec![broken, speaks()]);
        let (_, make) = test.play();
        let (is_made, state) = test.make(make);
        assert!(!is_made && matches!(state, State::Failed(_)), "{state:?}");
        let (speak, make) = test.play();
        assert!(test.make(make).0);
        assert_eq!(test.take(speak, None, 10), Some((0, 0.0, 10)));
        assert_eq!(test.loads.load(Ordering::Relaxed), 2);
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
    fn a_model_is_found_in_its_folder() {
        let root = tempfile::tempdir().unwrap();
        let library = Library::open(&root.path().join("library")).unwrap();
        let new = FolderProperties { name: "Mine".into(), icon: "star".into(), continuous_playback: true };
        let folder = library.add_folder(new, None, None).unwrap();
        let entry = library.add_entry(folder, "One".into(), "Alpha beta.").unwrap();
        let place = Place { entry, offset: 0, text: library.entry(entry).unwrap().text };
        let (library, models) = (Arc::new(KoroLibrary(library)), root.path().join("Models"));
        for (is_there, expected) in [(false, State::Waiting(Waiting::Model)), (true, State::Preparing)] {
            if is_there {
                std::fs::create_dir_all(models.join("phonon")).unwrap();
            }
            let player = KoroPlayer::new(library.clone(), models.clone());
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
