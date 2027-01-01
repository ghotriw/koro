//! The tests of koro-swift's `AudioQueue` and `SpeechWork`, with a real library and a fake speaker and encoder. What happens meanwhile is done
//! between two words, on the same thread.

use std::collections::HashMap;
use std::fs;
use std::ops::Range;
use std::path::Path;
use std::sync::{Arc, Mutex};

use koro_library::{
    AudioOrigin, AudioState, FolderProperties, JobFailure, JobKind, Library, NewAudio, RecordingFormat,
    Speech as Voiced, TextChange, TimedWord, Uuid,
};
use koro_speech::{Align, Error, Flow, Speaker, Speech, Unit, WordInRecording};
use tempfile::TempDir;

use crate::{Conversion, Converter, Encoder, JobState, Models, Pack, SpeechEngine, Tools, Work};

mod aligning;

/// Samples of a word.
const WORD: usize = 2400;

type Shared<T> = Arc<Mutex<T>>;
type Happens = Arc<Mutex<Vec<(&'static str, Box<dyn FnOnce(&App) + Send>)>>>;

struct App {
    library: Library,
    models: Models,
    work: Work,
    folder: Uuid,
    /// What the speaker was asked to speak, from the first word of each call, with the voice.
    calls: Shared<Vec<(String, String)>>,
    /// Before the word is spoken, once.
    happens: Happens,
    /// The speaker fails at these words, once each.
    fails_at: Shared<Vec<&'static str>>,
    encoders: Arc<Mutex<Encoders>>,
    /// The recording is copied, and has so many bytes.
    copy_size: Mutex<Option<u64>>,
    root: TempDir,
}

#[derive(Default)]
struct Encoders {
    /// The files that were begun, finished and cancelled.
    counts: [u32; 3],
    /// What the next calls of `append` answer.
    answers: Vec<Result<(), String>>,
    is_full: bool,
    is_broken: bool,
    fails_to_finish: bool,
    conversions: Vec<Conversion>,
    /// What the aligner was given to pass over.
    ignored: Vec<Range<f64>>,
    percents: Vec<u8>,
}

struct Fake {
    app: Arc<Mutex<Option<usize>>>,
    calls: Shared<Vec<(String, String)>>,
    happens: Happens,
    fails_at: Shared<Vec<&'static str>>,
}

/// The samples of a word tell which one it is.
fn sound_of(word: &str) -> f32 {
    word.bytes().fold(0_u32, |sum, byte| (sum * 31 + u32::from(byte)) % 65_521) as f32
}

/// A group ends with every sentence.
impl Speaker for Fake {
    fn speak(&mut self, text: &str, voice: &str, _: f64, give: &mut dyn FnMut(Speech) -> Flow) -> Result<(), Error> {
        self.calls.lock().unwrap().push((text.split(' ').next().unwrap().into(), voice.into()));
        let (mut words, mut offset) = (vec![], 0);
        for (index, word) in text.split_inclusive(' ').enumerate() {
            let name = word.trim_end().trim_end_matches('.');
            let mut happens = self.happens.lock().unwrap();
            let found = happens.iter().position(|(at, _)| *at == name).map(|at| happens.remove(at).1);
            drop(happens);
            if let Some(action) = found {
                // The app outlives every call of `work`.
                let app = self.app.lock().unwrap().unwrap() as *const App;
                action(unsafe { &*app });
            }
            let mut fails_at = self.fails_at.lock().unwrap();
            if let Some(at) = fails_at.iter().position(|at| *at == name) {
                fails_at.remove(at);
                return Err(Error::Phonon("the engine broke".into()));
            }
            drop(fails_at);
            if give(Speech::Sound(&[sound_of(name); WORD])).is_break() {
                return Ok(());
            }
            let length = |text: &str| text.encode_utf16().count() as u32;
            let start = (index * WORD) as f64 / 24_000.0;
            let end_offset = offset + length(name);
            words.push(TimedWord { start_offset: offset, end_offset, start, end: start + 0.1 });
            offset += length(word);
            let is_end = word.ends_with(". ") || offset == length(text);
            if is_end && give(Speech::Group { end: offset, words: std::mem::take(&mut words) }).is_break() {
                return Ok(());
            }
        }
        Ok(())
    }
}

struct FakeEncoder {
    samples: Vec<f32>,
    file: std::path::PathBuf,
    state: Arc<Mutex<Encoders>>,
    /// It outlives every call of `work`.
    app: usize,
}

impl Encoder for FakeEncoder {
    fn append(&mut self, samples: &[f32]) -> Result<(), String> {
        self.samples.extend_from_slice(samples);
        let mut state = self.state.lock().unwrap();
        if state.answers.is_empty() { Ok(()) } else { state.answers.remove(0) }
    }
    fn finish(&mut self) -> Result<(), String> {
        let app = unsafe { &*(self.app as *const App) };
        happens_at("the encoder ends", &app.happens, app);
        let mut state = self.state.lock().unwrap();
        state.counts[1] += 1;
        if state.fails_to_finish {
            return Err("it cannot finish".into());
        }
        let bytes: Vec<u8> = self.samples.iter().flat_map(|sample| sample.to_le_bytes()).collect();
        fs::write(&self.file, bytes).map_err(|error| error.to_string())
    }
    fn cancel(&mut self) {
        self.state.lock().unwrap().counts[2] += 1;
    }
}

/// The recordings here are texts. Converting one takes two steps, and keeps the text.
struct FakeConverter {
    from: std::path::PathBuf,
    to: std::path::PathBuf,
    steps: u32,
    app: usize,
}

impl Converter for FakeConverter {
    fn seconds(&self) -> f64 {
        30.0
    }
    fn copy_size(&self) -> Option<u64> {
        let app = unsafe { &*(self.app as *const App) };
        *app.copy_size.lock().unwrap()
    }
    fn step(&mut self) -> Result<Option<f64>, String> {
        let app = unsafe { &*(self.app as *const App) };
        self.steps += 1;
        happens_at("the conversion goes on", &app.happens, app);
        if app.encoders.lock().unwrap().answers.pop().is_some() {
            return Err("it cannot be converted".into());
        }
        if self.steps < 2 {
            return Ok(Some(0.5));
        }
        fs::copy(&self.from, &self.to).map_err(|error| error.to_string())?;
        app.encoders.lock().unwrap().counts[1] += 1;
        Ok(None)
    }
    fn cancel(&mut self) {
        let app = unsafe { &*(self.app as *const App) };
        app.encoders.lock().unwrap().counts[2] += 1;
    }
}

/// Hears the words that the recording has, wherever they are in it, a word in half a second. It reports three times.
struct FakeAligner(Arc<Mutex<Option<usize>>>);

impl Align for FakeAligner {
    fn align(
        &mut self,
        recording: &Path,
        text: &str,
        ignored: &[Range<f64>],
        progress: &mut dyn FnMut(f64) -> Flow,
    ) -> Result<Vec<WordInRecording>, Error> {
        let app = unsafe { &*(self.0.lock().unwrap().unwrap() as *const App) };
        app.encoders.lock().unwrap().ignored = ignored.to_vec();
        for seconds in [10.0, 20.0, 30.0] {
            happens_at("the aligner listens", &app.happens, app);
            if progress(seconds).is_break() {
                return Err(Error::Cancelled);
            }
        }
        let recorded = fs::read_to_string(recording).unwrap();
        let recorded: Vec<_> = recorded.split_whitespace().map(name).collect();
        let (mut words, mut offset, mut time) = (vec![], 0, 0.0);
        for word in text.split_inclusive(char::is_whitespace) {
            let (start_offset, said) = (offset, name(word.trim_end()));
            offset += word.encode_utf16().count() as u32;
            if said.is_empty() {
                continue;
            }
            let spoken = recorded.contains(&said);
            let end_offset = start_offset + said.encode_utf16().count() as u32;
            let end = if spoken { time + 0.4 } else { time };
            let word = TimedWord { start_offset, end_offset, start: time, end };
            words.push(WordInRecording { word, spoken, score: Some(if spoken { 0.9 } else { 0.0 }) });
            time += if spoken { 0.5 } else { 0.0 };
        }
        Ok(words)
    }
}

/// Does what happens at this moment, once.
fn happens_at(moment: &str, happens: &Happens, app: &App) {
    let mut all = happens.lock().unwrap();
    let found = all.iter().position(|(at, _)| *at == moment).map(|at| all.remove(at).1);
    drop(all);
    if let Some(action) = found {
        action(app);
    }
}

struct FakeTools<'a>(&'a App);

impl Tools for FakeTools<'_> {
    fn free_space(&self) -> Option<u64> {
        Some(if self.0.encoders.lock().unwrap().is_full { 0 } else { u64::MAX })
    }
    fn encoder(&self, file: &Path) -> Result<Box<dyn Encoder>, String> {
        fs::write(file, "half").unwrap();
        happens_at("the encoder opens", &self.0.happens, self.0);
        let state = self.0.encoders.clone();
        if state.lock().unwrap().is_broken {
            return Err("no encoder".into());
        }
        state.lock().unwrap().counts[0] += 1;
        Ok(Box::new(FakeEncoder { samples: vec![], file: file.into(), state, app: &raw const *self.0 as usize }))
    }
    fn converter(&self, from: &Path, to: &Path, conversion: &Conversion) -> Result<Box<dyn Converter>, String> {
        happens_at("the converter opens", &self.0.happens, self.0);
        let mut state = self.0.encoders.lock().unwrap();
        state.counts[0] += 1;
        state.conversions.push(*conversion);
        Ok(Box::new(FakeConverter { from: from.into(), to: to.into(), steps: 0, app: &raw const *self.0 as usize }))
    }
    fn progress(&self, _: Uuid, percent: u8) {
        if percent == 0 {
            happens_at("the job begins", &self.0.happens, self.0);
        }
        self.0.encoders.lock().unwrap().percents.push(percent);
    }
}

const ONE: &str = "Alpha beta. Gamma delta. Epsilon zeta.";
const TWO: &str = "Uno due. Tre quattro.";

fn voice(name: &str) -> Voiced {
    Voiced { voice: format!("phonon:{name}"), speed: 1.0 }
}

fn app() -> Box<App> {
    app_on(&[Unit::Cpu])
}

fn app_on(units: &'static [Unit]) -> Box<App> {
    let root = tempfile::tempdir().unwrap();
    let library = Library::open(&root.path().join("Library")).unwrap();
    let new = FolderProperties { name: "Mine".into(), icon: "star".into(), continuous_playback: true };
    let folder = library.add_folder(new, None, None).unwrap();
    let (calls, happens, fails_at) = (Shared::<Vec<_>>::default(), Happens::default(), Shared::<Vec<_>>::default());
    let address = Arc::new(Mutex::new(None));
    let (for_calls, for_happens, for_fails, for_app) =
        (Arc::clone(&calls), happens.clone(), Arc::clone(&fails_at), address.clone());
    let engine = SpeechEngine::new(units, move |_, _| {
        let (calls, happens) = (for_calls.clone(), for_happens.clone());
        Ok(Box::new(Fake { app: for_app.clone(), calls, happens, fails_at: for_fails.clone() }))
    });
    let for_aligner = address.clone();
    let engine = engine.with_aligner(move || Ok(Box::new(FakeAligner(for_aligner.clone()))));
    let models = root.path().join("Models");
    fs::create_dir_all(models.join("phonon")).unwrap();
    fs::create_dir_all(models.join("aligner")).unwrap();
    let models = Models::open(models, Pack::all(), Arc::new(engine));
    let (work, encoders) = (Work::default(), Arc::default());
    let copy_size = Mutex::default();
    let app = Box::new(App { library, models, work, folder, calls, happens, fails_at, encoders, copy_size, root });
    *address.lock().unwrap() = Some(&raw const *app as usize);
    app
}

impl App {
    fn entry(&self, text: &str) -> Uuid {
        self.library.add_entry(self.folder, "Entry".into(), text, None).unwrap()
    }

    fn versions(&self) -> impl Fn(&str) -> String {
        |voice| self.models.version_for(voice)
    }

    fn generate(&self, entries: &[Uuid]) {
        self.library.generate(entries, voice("Anna"), &self.versions()).unwrap();
    }

    fn again(&self, entry: Uuid, name: &str) {
        let entry = self.library.entry(entry).unwrap();
        self.library.generate_again(entry.id, voice(name), entry.audio_hash.as_deref(), &self.versions()).unwrap();
    }

    fn at(&self, word: &'static str, action: impl FnOnce(&App) + Send + 'static) {
        self.happens.lock().unwrap().push((word, Box::new(action)));
    }

    fn step(&self) -> bool {
        self.work.work(&self.library, &self.models, &FakeTools(self)).unwrap()
    }

    /// Until there is nothing to do.
    fn run(&self) {
        for _ in 0..50 {
            if !self.step() {
                return;
            }
        }
        panic!("it never ends");
    }

    fn listens(&self, is_wanted: bool) {
        self.models.engine().set_wanted(is_wanted);
    }

    fn calls(&self) -> Vec<String> {
        self.calls.lock().unwrap().iter().map(|(word, _)| word.clone()).collect()
    }

    fn counts(&self) -> [u32; 3] {
        self.encoders.lock().unwrap().counts
    }

    fn state(&self, entry: Uuid) -> Option<JobState> {
        let job = self.library.job(entry).unwrap()?;
        Some(self.work.state(&job, &self.models))
    }

    fn has_audio(&self, entry: Uuid) -> bool {
        self.library.entry(entry).unwrap().audio != AudioState::None
    }

    /// Every word of the text is there once, in its order, and is heard at its time.
    #[track_caller]
    fn assert_whole(&self, entry: Uuid) {
        let AudioState::Here(file) = self.library.entry(entry).unwrap().audio else { panic!("there is no audio") };
        let bytes = fs::read(file).unwrap();
        let samples: Vec<_> = bytes.chunks(4).map(|bytes| f32::from_le_bytes(bytes.try_into().unwrap())).collect();
        let text: Vec<u16> = self.library.text(entry).unwrap().unwrap().1.encode_utf16().collect();
        let expected: Vec<_> = String::from_utf16(&text).unwrap().split_whitespace().map(name).collect();
        let words = self.library.words(entry).unwrap();
        let said =
            |word: &TimedWord| String::from_utf16(&text[word.start_offset as usize..word.end_offset as usize]).unwrap();
        assert_eq!(words.iter().map(said).collect::<Vec<_>>(), expected);
        assert_eq!(samples.len(), words.len() * WORD);
        for word in &words {
            let at = (word.start * 24_000.0).round() as usize;
            assert!(samples[at..at + WORD].iter().all(|sample| *sample == sound_of(&said(word))), "{}", said(word));
        }
        // Nothing half-made is left.
        assert_eq!(fs::read_dir(self.library.place_to_make("")).unwrap().count(), 0);
    }

    fn voice_of(&self, entry: Uuid) -> String {
        match self.library.entry(entry).unwrap().audio_origin {
            Some(AudioOrigin::Generated { voice, .. }) => voice,
            origin => panic!("{origin:?}"),
        }
    }

    fn cancel(&self, entry: Uuid) {
        self.library.cancel_jobs(&[entry]).unwrap();
    }

    fn edit(&self, entry: Uuid, to: &str) {
        let from = self.library.markdown(entry).unwrap();
        self.library.edit_entry(entry, None, Some(TextChange { from, to: to.into() }), None).unwrap();
    }

    /// Audio that comes from elsewhere.
    fn install(&self, entry: Uuid, name: &str) {
        let file = self.root.path().join(name);
        fs::write(&file, name).unwrap();
        let text = self.library.entry(entry).unwrap().text;
        let words = vec![TimedWord { start_offset: 0, end_offset: 3, start: 0.0, end: 1.0 }];
        let origin = AudioOrigin::Generated { voice: name.into(), speed: 1.0, model_version: "1".into() };
        self.library.install_audio(entry, NewAudio { file, origin, text, words }).unwrap();
    }
}

fn name(word: &str) -> String {
    word.trim_end_matches('.').into()
}

#[test]
fn a_job_is_done_and_there_is_nothing_more() {
    let app = app();
    let entry = app.entry(ONE);
    assert!(!app.step());
    app.generate(&[entry]);
    assert_eq!(app.state(entry), Some(JobState::Waiting));
    app.run();
    app.assert_whole(entry);
    assert_eq!((app.voice_of(entry).as_str(), app.state(entry)), ("phonon:Anna", None));
    assert_eq!(app.counts(), [1, 1, 0]);
    let percents = app.encoders.lock().unwrap().percents.clone();
    assert!(percents.is_sorted() && percents[0] == 0 && *percents.last().unwrap() == 100, "{percents:?}");
}

#[test]
fn jobs_are_done_one_after_the_other_in_their_order() {
    let app = app();
    let (one, two, three) = (app.entry(ONE), app.entry(TWO), app.entry("Last."));
    app.generate(&[three, two, one]);
    app.generate(&[three]);
    app.run();
    assert_eq!(app.calls(), ["Last.", "Alpha", "Uno"]);
    [one, two, three].iter().for_each(|entry| app.assert_whole(*entry));
}

#[test]
fn progress_is_shown_while_it_works() {
    let app = app();
    let entry = app.entry(ONE);
    app.generate(&[entry]);
    app.at("Epsilon", move |app| assert_eq!(app.state(entry), Some(JobState::Working { percent: 65 })));
    app.run();
    assert!(app.happens.lock().unwrap().is_empty());
}

/// Somebody plays a text that has no audio.
#[test]
fn listening_interrupts_it_and_it_goes_on_from_the_last_whole_group() {
    let app = app();
    let entry = app.entry(ONE);
    app.generate(&[entry]);
    app.at("delta", |app| app.listens(true));
    assert!(!app.step(), "somebody listens");
    assert!(!app.step());
    assert_eq!((app.calls(), app.state(entry)), (vec!["Alpha".into()], Some(JobState::Waiting)));
    app.listens(false);
    app.run();
    assert_eq!(app.calls(), ["Alpha", "Gamma"]);
    app.assert_whole(entry);
    assert_eq!(app.counts(), [1, 1, 0]);
}

#[test]
fn in_the_background_nothing_is_done_and_then_it_goes_on() {
    let app = app();
    let entry = app.entry(ONE);
    app.generate(&[entry]);
    app.at("Epsilon", |app| app.work.set_paused(true));
    assert!(!app.step());
    app.work.set_paused(false);
    app.run();
    assert_eq!(app.calls(), ["Alpha", "Epsilon"]);
    app.assert_whole(entry);
}

/// Then everything is made that was asked for.
#[test]
fn an_interruption_at_the_last_word_ends_it() {
    let app = app();
    let entry = app.entry(ONE);
    app.generate(&[entry]);
    app.at("zeta", |app| app.listens(true));
    app.step();
    app.listens(false);
    app.run();
    app.assert_whole(entry);
}

#[test]
fn a_job_asked_for_by_itself_interrupts_the_chapters_which_start_over() {
    let app = app();
    let (one, two, three) = (app.entry(ONE), app.entry(TWO), app.entry("Last."));
    app.generate(&[one, two]);
    app.at("Gamma", move |app| app.again(three, "Clara"));
    app.run();
    // One unfinished file at most is kept, and another job takes its place.
    assert_eq!(app.calls(), ["Alpha", "Last.", "Alpha", "Uno"]);
    assert_eq!((app.voice_of(three).as_str(), app.counts()), ("phonon:Clara", [4, 3, 1]));
    [one, two, three].iter().for_each(|entry| app.assert_whole(*entry));
}

#[test]
fn one_job_does_not_interrupt_its_equal() {
    let app = app();
    let (one, two) = (app.entry(ONE), app.entry(TWO));
    app.generate(&[one]);
    app.at("Gamma", move |app| app.generate(&[two]));
    app.at("delta", |app| app.listens(true));
    app.step();
    app.listens(false);
    app.run();
    assert_eq!(app.calls(), ["Alpha", "Gamma", "Uno"]);
}

#[test]
fn an_interrupted_chapter_goes_on_before_an_earlier_one_that_came_meanwhile() {
    let app = app();
    let (one, two, three) = (app.entry(TWO), app.entry(ONE), app.entry("Last."));
    app.generate(&[two, three]);
    app.at("Gamma", |app| app.listens(true));
    app.step();
    app.generate(&[one, three]);
    app.listens(false);
    app.run();
    assert_eq!(app.calls(), ["Alpha", "Gamma", "Uno", "Last."]);
    app.assert_whole(two);
}

#[test]
fn what_changes_meanwhile_ends_it_at_once() {
    // Another text, another audio, another voice; cancelled; deleted.
    type Change = fn(&App, Uuid);
    let edited: Change = |app, entry| app.edit(entry, TWO);
    let arrived: Change = |app, entry| app.install(entry, "sync");
    let voiced: Change = |app, entry| app.again(entry, "Clara");
    let cancelled: Change = |app, entry| app.cancel(entry);
    let deleted: Change = |app, entry| app.library.delete_entry(entry).unwrap();
    for (change, calls) in [(edited, 2), (arrived, 1), (voiced, 2), (cancelled, 1), (deleted, 1)] {
        // While it works, and while it rests.
        for rests in [false, true] {
            let app = app();
            let entry = app.entry(ONE);
            app.generate(&[entry]);
            if rests {
                app.at("Gamma", |app| app.listens(true));
                app.step();
                change(&app, entry);
                app.listens(false);
            } else {
                app.at("Gamma", move |app| change(app, entry));
                app.at("delta", |_| panic!("it goes on"));
            }
            if calls == 2 && !rests {
                app.step();
                app.happens.lock().unwrap().clear();
            }
            if !rests && calls == 1 {
                app.at("Epsilon", |_| panic!("it goes on"));
            }
            app.run();
            assert_eq!(app.calls().len(), calls, "rests: {rests}");
            assert_eq!(app.counts(), [calls as u32, calls as u32 - 1, 1]);
            assert!(app.library.jobs().unwrap().is_empty());
            if calls == 2 {
                app.assert_whole(entry);
            }
            assert_eq!(fs::read_dir(app.library.place_to_make("")).unwrap().count(), 0);
        }
    }
}

#[test]
fn a_change_of_something_else_does_not_disturb_it() {
    let app = app();
    let (one, two) = (app.entry(ONE), app.entry(TWO));
    app.generate(&[one]);
    app.at("beta", move |app| app.edit(two, "Another."));
    app.at("delta", move |app| app.library.set_finished(one, true).unwrap());
    app.run();
    assert_eq!((app.calls().len(), app.counts()), (1, [1, 1, 0]));
}

#[test]
fn a_failed_job_is_told_and_the_next_one_follows() {
    let app = app();
    let (one, two) = (app.entry(ONE), app.entry(TWO));
    app.generate(&[one, two]);
    app.fails_at.lock().unwrap().push("Gamma");
    app.run();
    assert_eq!(app.state(one), Some(JobState::Failed(JobFailure::Other("Phonon: the engine broke".into()))));
    app.assert_whole(two);
    assert_eq!((app.has_audio(one), app.counts()), (false, [2, 1, 1]));
    app.library.retry_job(one).unwrap();
    app.run();
    app.assert_whole(one);
}

/// iOS refuses the Neural Engine at times.
#[test]
fn another_unit_goes_on_from_the_last_whole_group() {
    let app = app_on(&[Unit::NeuralEngine, Unit::Cpu]);
    let entry = app.entry(ONE);
    app.generate(&[entry]);
    app.fails_at.lock().unwrap().push("delta");
    app.run();
    assert_eq!((app.calls(), app.counts()), (vec!["Alpha".into(), "Gamma".into()], [1, 1, 0]));
    app.assert_whole(entry);
}

#[test]
fn a_text_with_nothing_to_say_fails_with_that() {
    let app = app();
    let entry = app.entry("— … —");
    app.generate(&[entry]);
    app.run();
    assert_eq!(app.state(entry), Some(JobState::Failed(JobFailure::NothingToSay)));
    assert_eq!(app.counts(), [0, 0, 0]);
}

/// An engine need not say what cannot be said.
#[test]
fn what_cannot_be_said_at_the_end_is_not_waited_for() {
    let app = app();
    let entry = app.entry("Alpha beta. — …");
    app.generate(&[entry]);
    app.at("—", |app| app.listens(true));
    app.step();
    app.listens(false);
    app.run();
    assert_eq!(app.calls(), ["Alpha"]);
    assert!(app.has_audio(entry));
}

#[test]
fn without_space_a_job_fails_before_it_begins_and_when_it_goes_on() {
    let app = app();
    let (one, two) = (app.entry(ONE), app.entry(TWO));
    app.encoders.lock().unwrap().is_full = true;
    app.generate(&[one]);
    app.run();
    // 38 characters at 15 a second, 22 MB an hour, half as much again.
    let needed = (38.0_f64 / 15.0 / 3600.0 * 22e6 * 1.5).ceil() as u64;
    assert_eq!(app.state(one), Some(JobState::Failed(JobFailure::NoSpace { needed })));
    assert_eq!(app.counts(), [0, 0, 0]);

    app.encoders.lock().unwrap().is_full = false;
    app.generate(&[two]);
    app.at("Tre", |app| app.listens(true));
    app.step();
    app.listens(false);
    app.encoders.lock().unwrap().is_full = true;
    app.run();
    assert!(matches!(app.state(two), Some(JobState::Failed(JobFailure::NoSpace { .. }))));
    assert_eq!(app.counts(), [1, 0, 1]);
}

#[test]
fn an_encoder_that_fails_ends_the_job_unless_it_was_interrupted() {
    let app = app();
    let entry = app.entry(ONE);
    let fails = || Err("the encoder broke".to_owned());
    app.generate(&[entry]);
    app.encoders.lock().unwrap().answers = vec![Ok(()), fails()];
    app.run();
    assert_eq!(app.state(entry), Some(JobState::Failed(JobFailure::Other("the encoder broke".into()))));
    assert_eq!(app.counts(), [1, 0, 1]);

    // It did not bear the pause, so the job starts over, once.
    app.library.retry_job(entry).unwrap();
    app.at("Gamma", |app| app.listens(true));
    app.step();
    app.listens(false);
    app.encoders.lock().unwrap().answers = vec![fails()];
    app.run();
    assert_eq!(app.counts(), [3, 1, 2]);
    app.assert_whole(entry);

    // A disk that is full now says so.
    app.again(entry, "Clara");
    app.encoders.lock().unwrap().answers = vec![fails()];
    app.at("Alpha", |app| app.encoders.lock().unwrap().is_full = true);
    app.run();
    assert!(matches!(app.state(entry), Some(JobState::Failed(JobFailure::NoSpace { .. }))));
    assert_eq!(app.voice_of(entry), "phonon:Anna");
}

#[test]
fn a_job_without_its_model_waits_and_the_others_go_on() {
    let app = app();
    let (one, two) = (app.entry(ONE), app.entry(TWO));
    let other = Voiced { voice: "other:Eve".into(), speed: 1.0 };
    app.library.generate_again(one, other, None, &app.versions()).unwrap();
    app.generate(&[two]);
    app.run();
    app.assert_whole(two);
    assert_eq!(app.state(one), Some(JobState::NoModel { model: "other".into() }));

    // The model is deleted while a job rests: what was made of it goes too.
    app.again(two, "Clara");
    app.at("Tre", |app| app.listens(true));
    app.step();
    app.listens(false);
    app.models.delete("phonon").unwrap();
    assert!(!app.step());
    assert_eq!((app.state(two), app.counts()), (Some(JobState::NoModel { model: "phonon".into() }), [2, 1, 1]));
    fs::create_dir_all(app.root.path().join("Models/phonon")).unwrap();
    app.run();
    app.assert_whole(two);
}

/// The app stays alive for these, and for no others.
#[test]
fn what_can_be_done_is_told() {
    let app = app();
    let [one, two, three] = [ONE, TWO, ONE].map(|text| app.entry(text));
    let to_do =
        || -> Vec<Uuid> { app.work.to_do(&app.library, &app.models).unwrap().iter().map(|job| job.entry).collect() };
    assert!(to_do().is_empty());
    let other = Voiced { voice: "other:Eve".into(), speed: 1.0 };
    app.library.generate_again(one, other, None, &app.versions()).unwrap();
    app.generate(&[two, three]);
    assert_eq!(to_do(), [two, three]);
    assert_eq!(app.work.to_do(&app.library, &app.models).unwrap()[0].title, "Entry");
    app.listens(true);
    assert!(!app.step());
    assert_eq!(to_do(), [two, three], "they wait for the listener");
    app.listens(false);
    app.fails_at.lock().unwrap().push("Uno");
    app.run();
    assert!(to_do().is_empty());
}

#[test]
fn a_model_that_works_is_not_deleted() {
    let app = app();
    let entry = app.entry(ONE);
    app.generate(&[entry]);
    app.at("Gamma", |app| assert!(app.models.delete("phonon").is_err()));
    app.run();
    app.assert_whole(entry);
}

/// Before the engine says a word.
#[test]
fn what_changes_while_a_job_is_prepared_is_seen_at_once() {
    let app = app();
    let (one, two, three) = (app.entry(ONE), app.entry(TWO), app.entry("Last."));
    app.generate(&[one, two]);
    app.at("the encoder opens", move |app| app.cancel(one));
    app.step();
    assert!(app.calls().is_empty());
    app.at("the encoder opens", move |app| app.again(three, "Anna"));
    app.run();
    assert_eq!(app.calls(), ["Last.", "Uno"]);
}

/// What it began to speak would be of no use.
#[test]
fn a_model_that_was_replaced_meanwhile_speaks_from_the_start() {
    let app = app();
    let entry = app.entry(ONE);
    app.generate(&[entry]);
    app.at("the encoder opens", |app| {
        let new = r#"{"version": "new", "revision": "", "size": 1}"#;
        fs::write(app.root.path().join("Models/phonon/.installed"), new).unwrap();
    });
    assert!(app.step());
    assert!(app.calls().is_empty());
    app.run();
    app.assert_whole(entry);
    assert_eq!(app.calls(), ["Alpha"]);
}

/// The failure is of the text that is gone.
#[test]
fn a_failure_of_an_earlier_text_does_not_stop_the_job() {
    let app = app();
    let entry = app.entry(ONE);
    app.generate(&[entry]);
    app.encoders.lock().unwrap().fails_to_finish = true;
    app.at("the encoder ends", move |app| app.edit(entry, TWO));
    assert!(app.step());
    assert_eq!(app.state(entry), Some(JobState::Waiting));
    // Whoever has finished is not cancelled too.
    assert_eq!(app.counts(), [1, 1, 0]);
    app.encoders.lock().unwrap().fails_to_finish = false;
    app.run();
    app.assert_whole(entry);
}

#[test]
fn an_encoder_that_does_not_open_leaves_no_file() {
    let app = app();
    let entry = app.entry(ONE);
    app.generate(&[entry]);
    app.encoders.lock().unwrap().is_broken = true;
    app.run();
    assert_eq!(app.state(entry), Some(JobState::Failed(JobFailure::Other("no encoder".into()))));
    assert_eq!(fs::read_dir(app.library.place_to_make("")).unwrap().count(), 0);
}

/// Nobody waits for themself.
#[test]
fn a_call_from_within_the_work_does_nothing() {
    let app = app();
    let entry = app.entry(ONE);
    app.generate(&[entry]);
    app.at("Gamma", |app| assert!(!app.step()));
    app.run();
    app.assert_whole(entry);
}

/// What the user asked for and did not take back, with the voice.
type Wanted = Shared<HashMap<Uuid, &'static str>>;

const TEXTS: [&str; 4] = [ONE, TWO, "Last.", "Ein zwei. Drei vier. Alpha — beta 😀 gamma. — …"];

/// In the place of a voice.
const RECORDING: &str = "a recording";

fn happen(app: &App, wanted: &Wanted, entries: &[Uuid], random: u64) {
    let entry = entries[(random / 16) as usize % entries.len()];
    let name = ["Anna", "Clara"][(random / 64) as usize % 2];
    let mut wanted = wanted.lock().unwrap();
    let is_there = app.library.entry(entry).is_ok();
    let is_recorded = is_there
        && app.library.entry(entry).unwrap().audio_origin.is_some_and(|it| matches!(it, AudioOrigin::UserFile { .. }));
    match random % 19 {
        16 | 17 if is_there => {
            // It has the words of every text.
            let file = app.root.path().join("all.mp3");
            fs::write(&file, TEXTS.join(" ")).unwrap();
            let format = RecordingFormat { tempo: 1.0, bit_rate: 64_000, is_stereo: false };
            app.library.choose_file(entry, &file, "all.mp3", format, None).unwrap();
            let agreed: Vec<_> = app.library.entry(entry).unwrap().audio_hash.into_iter().collect();
            assert_eq!(app.library.align(&[entry], &agreed, &app.versions()).unwrap(), 1);
            wanted.insert(entry, RECORDING);
        }
        18 => {
            app.library.forget_file(entry).unwrap();
            if app.library.job(entry).is_ok_and(|job| job.is_none())
                && !is_recorded
                && wanted.get(&entry) == Some(&RECORDING)
            {
                wanted.remove(&entry);
            }
        }
        0..=3 if is_there => {
            app.library.forget_file(entry).unwrap();
            app.again(entry, name);
            wanted.insert(entry, name);
        }
        4 => {
            app.cancel(entry);
            wanted.remove(&entry);
        }
        5 if is_there && !is_recorded => {
            // A job goes on with the new text, and audio that was made of the old one goes.
            app.edit(entry, TEXTS[(random / 128) as usize % 4]);
            if app.library.job(entry).unwrap().is_none() && !app.has_audio(entry) {
                wanted.remove(&entry);
            }
        }
        6 if is_there => {
            app.install(entry, "sync");
            // It does not take the place of a recording that is to come.
            if app.library.job(entry).unwrap().is_none_or(|job| job.kind != JobKind::Align) {
                wanted.remove(&entry);
            }
        }
        7 if random.is_multiple_of(5) && is_there => {
            app.library.delete_entry(entry).unwrap();
            wanted.remove(&entry);
        }
        8 | 9 => app.listens(true),
        10 | 11 => app.listens(false),
        12 => app.work.set_paused(true),
        13 => app.work.set_paused(false),
        14 => app.fails_at.lock().unwrap().push(["Gamma", "due", "zwei"][(random / 128) as usize % 3]),
        _ => app.encoders.lock().unwrap().answers = vec![Ok(()), Err("the encoder broke".into())],
    }
}

/// Whatever happens and whenever, all that was asked for is made in the end, of the text and with the voice that were asked for last.
#[test]
fn whatever_happens_what_was_asked_for_is_made() {
    let seeds = std::env::var("KORO_SEED").map_or(0..150, |seed| seed.parse().map(|seed| seed..seed + 1).unwrap());
    for seed in seeds {
        println!("KORO_SEED={seed}");
        let mut state: u64 = 0x9E37_79B9_7F4A_7C15 ^ (seed + 1_u64).wrapping_mul(0x2545_F491_4F6C_DD1D);
        let mut random = move || {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            state >> 8
        };
        let mut app = app();
        let entries: Vec<_> = TEXTS.iter().map(|text| app.entry(text)).collect();
        let wanted = Wanted::default();
        for _ in 0..40 {
            match random() % 4 {
                0 => happen(&app, &wanted, &entries, random()),
                1 => {
                    let word =
                        ["Alpha", "beta", "delta", "zeta", "Uno", "quattro", "Last", "vier"][random() as usize % 8];
                    let (wanted, entries, random) = (wanted.clone(), entries.clone(), random());
                    app.at(word, move |app| happen(app, &wanted, &entries, random));
                }
                2 if random() % 4 == 0 => {
                    // The app ends and is started again.
                    app.work = Work::default();
                    let path = app.root.path().join("Library");
                    let empty = Library::open(&app.root.path().join("Other")).unwrap();
                    drop(std::mem::replace(&mut app.library, empty));
                    app.library = Library::open(&path).unwrap();
                }
                _ => _ = app.step(),
            }
            assert!(fs::read_dir(app.library.place_to_make("")).unwrap().count() <= 1);
        }
        app.happens.lock().unwrap().clear();
        app.fails_at.lock().unwrap().clear();
        app.encoders.lock().unwrap().answers.clear();
        app.listens(false);
        app.work.set_paused(false);
        entries.iter().for_each(|entry| app.library.retry_job(*entry).unwrap());
        app.run();
        assert!(app.library.jobs().unwrap().is_empty());
        for (&entry, name) in wanted.lock().unwrap().iter() {
            if *name == RECORDING {
                assert_eq!(
                    app.library.words(entry).unwrap().len(),
                    app.library.text(entry).unwrap().unwrap().1.split_whitespace().count()
                );
                assert!(matches!(app.library.entry(entry).unwrap().audio_origin, Some(AudioOrigin::UserFile { .. })));
            } else {
                assert_eq!(app.voice_of(entry), format!("phonon:{name}"));
                app.assert_whole(entry);
            }
        }
    }
}
