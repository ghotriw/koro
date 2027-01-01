//! The tests of koro-swift's player for files, against the machine and a real library, and those of what is new here. The
//! sound is a model of a player that does what it is told and reports when a test lets it.
//!
//! Every text is "alpha beta gamma delta", and its audio takes 100 seconds, 25 for each word.

mod books;
mod changes;
mod histories;
mod moves;
mod next;
mod places;
mod playing;
mod protocol;
mod readers;
mod speaking;
mod speech;
mod starts;

use std::cell::Cell;
use std::collections::HashSet;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use koro_library::*;
use tempfile::TempDir;

use crate::*;

const TEXT: &str = "alpha beta gamma delta";
/// Where the words of the text begin, and where it ends.
const WORDS: [u32; 4] = [0, 6, 11, 17];
const END: u32 = 22;
const LENGTH: f64 = 100.0;
/// A spoken word, in seconds.
const WORD: f64 = 2.0;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Chapter {
    Audio,
    Silent,
    /// Outside the flow of the book, with audio.
    Auxiliary,
    /// Without text.
    Picture,
}
use Chapter::{Audio, Auxiliary, Picture, Silent};

/// What the app has: the sound it was told to play.
#[derive(Default)]
struct Player {
    sound: Option<Loaded>,
    prepared: Option<(u64, PathBuf)>,
    /// The calls that make speech, in their order.
    makes: Vec<u64>,
    /// The number of the `Activate` that holds.
    session: Option<u64>,
    last: u64,
    loads: usize,
}

struct Loaded {
    number: u64,
    /// None of speech.
    file: Option<PathBuf>,
    is_ready: bool,
    plays: bool,
    seconds: f64,
    seek: Option<u64>,
    took: Option<u64>,
}

impl Player {
    fn take(&mut self, commands: &[Command]) {
        for Command { number, action } in commands {
            assert!(*number > self.last, "{number} after {}", self.last);
            self.last = *number;
            match action {
                Action::Load { file, start, plays, prepared, .. } => {
                    assert!(file.exists());
                    if let Some(prepared) = prepared {
                        assert_eq!(self.prepared.take(), Some((*prepared, file.clone())));
                    }
                    self.loads += 1;
                    self.sound = Some(Loaded {
                        number: *number,
                        file: Some(file.clone()),
                        is_ready: false,
                        plays: *plays,
                        seconds: *start,
                        seek: None,
                        took: *prepared,
                    });
                }
                Action::Speak { plays, .. } => {
                    self.loads += 1;
                    self.sound = Some(Loaded {
                        number: *number,
                        file: None,
                        is_ready: false,
                        plays: *plays,
                        seconds: 0.0,
                        seek: None,
                        took: None,
                    });
                }
                Action::Make => self.makes.push(*number),
                Action::Start => self.sound.as_mut().unwrap().plays = true,
                Action::Stop => self.sound.as_mut().unwrap().plays = false,
                Action::Seek { seconds, plays } => {
                    let sound = self.sound.as_mut().unwrap();
                    (sound.seconds, sound.plays, sound.seek) = (*seconds, *plays, Some(*number));
                }
                Action::SetRate(_) => assert!(self.sound.is_some()),
                Action::Unload => assert!(self.sound.take().is_some()),
                Action::Prepare { file } => {
                    assert!(self.prepared.is_none());
                    self.prepared = Some((*number, file.clone()));
                }
                Action::DropPrepared => assert!(self.prepared.take().is_some()),
                Action::Activate => self.session = Some(*number),
                Action::Deactivate => assert!(self.session.take().is_some()),
            }
        }
        assert!(self.sound.is_some() || self.prepared.is_none());
    }
}

#[derive(Default)]
struct Told(Mutex<Vec<Changes>>);

impl Observer for Told {
    fn changed(&self, changes: Changes) {
        self.0.lock().unwrap().push(changes);
    }
}

/// A library that a test can make unreadable.
struct Doubtful {
    library: Library,
    fails: Cell<bool>,
    /// Only the entries of a folder.
    queue_fails: Cell<bool>,
    /// Only the texts to be spoken.
    text_fails: Cell<bool>,
}

impl Doubtful {
    fn check(&self) -> Result<()> {
        if self.fails.get() { Err(std::io::Error::other("unreadable").into()) } else { Ok(()) }
    }
}

impl Shelf for Doubtful {
    fn track(&self, id: Uuid) -> Result<Option<Track>> {
        self.check()?;
        self.library.track(id)
    }
    fn text(&self, id: Uuid) -> Result<Option<(TextIdentity, String)>> {
        self.check()?;
        if self.text_fails.get() {
            return Err(std::io::Error::other("unreadable").into());
        }
        self.library.text(id)
    }
    fn whereabouts(&self, id: Uuid) -> Result<Option<Whereabouts>> {
        self.check()?;
        self.library.whereabouts(id)
    }
    fn queue(&self, folder: Uuid) -> Result<Vec<QueueItem>> {
        self.check()?;
        if self.queue_fails.get() {
            return Err(std::io::Error::other("unreadable").into());
        }
        self.library.queue(folder)
    }
    fn playing_entry(&self) -> Result<Option<Uuid>> {
        self.check()?;
        self.library.playing_entry()
    }
    fn note(&self, progress: &[Progress]) -> Result<()> {
        self.check()?;
        self.library.note(progress)
    }
    fn has_notes(&self) -> bool {
        self.library.has_notes()
    }
}

struct Test {
    shelf: Doubtful,
    root: TempDir,
    told: Arc<Told>,
    folder: Uuid,
    entries: Vec<Uuid>,
    machine: Machine,
    player: Player,
    now: u64,
    shown: Shown,
    /// Files that are no audio.
    broken: HashSet<PathBuf>,
    /// The notes are stored after each event, and the machine is told of it.
    stores: bool,
}

/// Entries of a collection.
fn collection(chapters: &[Chapter]) -> Test {
    let mut test = Test::new();
    test.folder = test.new_folder("Mine");
    for chapter in chapters {
        let entry = test.library().add_entry(test.folder, format!("Entry {}", test.entries.len()), TEXT, None).unwrap();
        test.entries.push(entry);
        if *chapter != Silent {
            test.install(entry, 1.0);
        }
    }
    test.told.0.lock().unwrap().clear();
    test
}

fn book(chapters: &[Chapter]) -> Test {
    let mut test = Test::new();
    test.add_book(chapters);
    test
}

fn even_words(pace: f64) -> Vec<TimedWord> {
    let ends = [5, 10, 16, 22];
    let word = |index: usize| TimedWord {
        start_offset: WORDS[index],
        end_offset: ends[index],
        start: index as f64 * 25.0 * pace,
        end: (index + 1) as f64 * 25.0 * pace,
    };
    (0..4).map(word).collect()
}

impl Test {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let library = Library::open(&root.path().join("library")).unwrap();
        let told = Arc::new(Told::default());
        library.set_observer(Some(told.clone()));
        Self {
            shelf: Doubtful {
                library,
                fails: Cell::new(false),
                queue_fails: Cell::new(false),
                text_fails: Cell::new(false),
            },
            root,
            told,
            folder: Uuid::nil(),
            entries: vec![],
            machine: Machine::new(),
            player: Player::default(),
            now: 1_000,
            shown: Shown::default(),
            broken: HashSet::new(),
            stores: true,
        }
    }

    fn library(&self) -> &Library {
        &self.shelf.library
    }

    fn new_folder(&self, name: &str) -> Uuid {
        let properties = FolderProperties { name: name.into(), icon: "star".into(), continuous_playback: true };
        self.library().add_folder(properties, None, None).unwrap()
    }

    /// Adds a book, which the test is about from now on.
    fn add_book(&mut self, chapters: &[Chapter]) {
        let file = epub(self.root.path(), chapters);
        let request = ImportRequest { file, file_name: None, parent: None, speech: None };
        self.folder = self.library().import_book(request, &Importing).unwrap().folder;
        self.entries = self.library().entries(self.folder).unwrap().iter().map(|entry| entry.id).collect();
        for (&entry, chapter) in self.entries.clone().iter().zip(chapters) {
            if matches!(chapter, Audio | Auxiliary) {
                self.install(entry, 1.0);
            }
        }
        self.told.0.lock().unwrap().clear();
    }

    fn entry(&self, index: usize) -> Entry {
        self.library().entry(self.entries[index]).unwrap()
    }

    // The library changes, and the machine is not told yet.

    /// New audio, whose words take `pace` times 25 seconds.
    fn install(&self, entry: Uuid, pace: f64) {
        self.install_words(entry, even_words(pace));
    }

    fn install_words(&self, entry: Uuid, words: Vec<TimedWord>) {
        let file = self.root.path().join(format!("{}.m4a", Uuid::new_v4()));
        std::fs::write(&file, Uuid::new_v4().as_bytes()).unwrap();
        let origin = AudioOrigin::Generated { voice: "aoede".into(), speed: 1.0, model_version: "1".into() };
        let text = self.library().entry(entry).unwrap().text;
        self.library().install_audio(entry, NewAudio { file, origin, text, words }).unwrap();
    }

    fn remove_audio(&self, entry: Uuid) {
        let hash = self.library().entry(entry).unwrap().audio_hash.unwrap();
        assert_eq!(self.library().remove_audio(&[AgreedAudio { entry, hash, is_recording: false }], None).unwrap(), 1);
    }

    fn edit(&self, entry: Uuid, body: &str) {
        let from = self.library().markdown(entry).unwrap();
        self.library()
            .edit_entry(
                entry,
                None,
                Some(TextChange { from, to: body.into() }),
                self.library().entry(entry).unwrap().audio_hash.as_deref(),
            )
            .unwrap();
    }

    fn set_plays_on(&self, plays_on: bool) {
        let folder = self.library().folder(self.folder).unwrap();
        let from =
            FolderProperties { name: folder.name, icon: folder.icon, continuous_playback: folder.continuous_playback };
        let to = FolderProperties { continuous_playback: plays_on, ..from.clone() };
        self.library().change_folder(self.folder, from, to, None).unwrap();
    }

    /// Another device was `later` milliseconds from now at a place in the entry, and in its book.
    fn arrive(&self, index: usize, offset: u32, seconds: Option<f64>, later: i64) {
        self.library().store().unwrap();
        let manifest = self.library().manifest().unwrap();
        let mut json = serde_json::to_value(&manifest).unwrap();
        let at = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as i64 + later;
        let id = self.entries[index].to_string();
        let find = |records: &mut serde_json::Value, id: &str| -> usize {
            records.as_array().unwrap().iter().position(|record| record["id"] == id).unwrap()
        };
        let place = find(&mut json["entries"], &id);
        let entry = &mut json["entries"][place];
        let text = entry["text"].clone();
        entry["place"] = serde_json::json!({ "offset": offset, "text": text, "at": at });
        if let Some(seconds) = seconds {
            entry["listened"] = serde_json::json!({ "seconds": seconds, "audio": entry["audio"]["hash"], "at": at });
        }
        if self.library().folder(self.folder).unwrap().kind == FolderKind::Book {
            let place = find(&mut json["folders"], &self.folder.to_string());
            json["folders"][place]["reading_place"] =
                serde_json::json!({ "entry": id, "offset": offset, "text": text, "at": at });
        }
        self.library().merge(&serde_json::from_value(json).unwrap(), &Nothing).unwrap();
    }

    // Events.

    fn send(&mut self, event: Event) -> Vec<Command> {
        if event == Event::InterruptionBegan {
            self.player.session = None;
        }
        let is_time = matches!(event, Event::Sound { report: Report::Time(_), .. });
        let answer = self.machine.handle(event, self.now, &self.shelf);
        self.player.take(&answer.commands);
        if let Some(shown) = answer.shown {
            self.shown = shown;
        }
        // Times are no occasion to store, except for what is noted with them.
        assert!(!answer.stores || self.library().has_notes());
        assert!(answer.stores || !self.library().has_notes() || is_time);
        self.check();
        if self.stores && answer.stores {
            self.library().store().unwrap();
            self.tell();
        }
        answer.commands
    }

    /// Tells the machine what changed in the library.
    fn tell(&mut self) {
        let told = std::mem::take(&mut *self.told.0.lock().unwrap());
        for changes in told {
            self.send(Event::LibraryChanged(changes));
        }
    }

    /// What holds after every event.
    fn check(&self) {
        let shown = &self.shown;
        if let Some(sound) = &self.player.sound {
            assert_eq!(shown.can_seek, sound.file.is_some());
            assert!(shown.can_skip);
            assert_eq!(sound.plays, shown.is_wanted);
            if let Ok(Some(track)) = self.library().track(shown.entry.unwrap())
                && self.told.0.lock().unwrap().is_empty()
            {
                assert_eq!(track.file(), sound.file.as_ref(), "what sounds is what is shown");
                if sound.file.is_none() {
                    let speech = self.machine.speeches().of(sound.number).expect("it is spoken");
                    assert_eq!((speech.entry, &speech.identity), (track.id, &track.text));
                }
            }
        } else {
            assert!(!shown.can_seek);
        }
        assert!(!(shown.state == State::Playing && self.player.session.is_none()));
        assert_eq!(shown.entry.is_none(), shown.state == State::Idle);
    }

    fn press(&mut self, button: Button) -> Vec<Command> {
        self.press_at(Source::MiniPlayer, button)
    }

    fn press_at(&mut self, from: Source, button: Button) -> Vec<Command> {
        self.send(Event::Button { from, button })
    }

    fn press_in(&mut self, reader: ReaderId, button: Button) -> Vec<Command> {
        self.press_at(Source::Reader(reader), button)
    }

    /// In what the mini player shows.
    fn seek(&mut self, to: Target) -> Vec<Command> {
        let entry = self.shown.entry.unwrap();
        self.press(Button::Seek { entry, to })
    }

    /// The same in its text.
    fn seek_text(&mut self, offset: u32) -> Vec<Command> {
        let text = self.library().entry(self.shown.entry.unwrap()).unwrap().text;
        self.seek(Target::Offset { offset, text })
    }

    fn seek_text_in(&mut self, reader: ReaderId, offset: u32) -> Vec<Command> {
        let text = self.library().entry(self.reader(reader).entry).unwrap().text;
        self.seek_in(reader, Target::Offset { offset, text })
    }

    /// In what the bar of the reader shows.
    fn seek_in(&mut self, reader: ReaderId, to: Target) -> Vec<Command> {
        let entry = self.reader(reader).entry;
        self.press_in(reader, Button::Seek { entry, to })
    }

    fn in_reader(&mut self, reader: ReaderId, event: ReaderEvent) -> Vec<Command> {
        self.send(Event::Reader { reader, event })
    }

    fn place(&self, index: usize, offset: u32) -> Place {
        Place { entry: self.entries[index], offset, text: self.entry(index).text }
    }

    fn book_id(&self, index: usize) -> Option<Uuid> {
        self.entry(index).reads_in_book.then_some(self.folder)
    }

    /// Opens a reader where the user was.
    fn open(&mut self, reader: ReaderId, index: usize) {
        let place = self.place(index, self.entry(index).place.unwrap_or(0));
        self.in_reader(reader, ReaderEvent::Opened { book: self.book_id(index), place, is_chosen: false });
    }

    /// Opens a reader at a chapter of the contents.
    fn open_chosen(&mut self, reader: ReaderId, index: usize) {
        let place = self.place(index, 0);
        self.in_reader(reader, ReaderEvent::Opened { book: self.book_id(index), place, is_chosen: true });
    }

    fn read(&mut self, reader: ReaderId, index: usize, offset: u32) {
        self.in_reader(reader, ReaderEvent::ReadTo(self.place(index, offset)));
    }

    /// Plays the entry from its place, in a reader of its own that stays open.
    fn play(&mut self, index: usize) {
        self.start(index);
        self.settle();
    }

    /// The same before anything is loaded.
    fn start(&mut self, index: usize) {
        let reader = 100 + index as u64;
        // A reader of a book that plays follows it, unless the user chose the chapter.
        if self.shown.in_book && self.shown.is_wanted {
            self.open_chosen(reader, index);
        } else {
            self.open(reader, index);
        }
        self.press_in(reader, Button::Play);
    }

    /// The entry is played from `seconds`, and paused if `playing` says so.
    fn play_at(&mut self, index: usize, seconds: f64, playing: bool) {
        self.play(index);
        self.seek(Target::Seconds(seconds));
        if !playing {
            self.press(Button::Pause);
        }
        self.settle();
    }

    /// The player loads and seeks until nothing is left to do.
    fn settle(&mut self) {
        loop {
            let Some(sound) = &mut self.player.sound else { return };
            let (number, report) = if !sound.is_ready {
                let Some(file) = &sound.file else {
                    if self.speech_begins() || self.make() {
                        continue;
                    }
                    return;
                };
                let is_broken = self.broken.contains(file);
                sound.is_ready = !is_broken;
                (sound.number, if is_broken { Report::Failed } else { Report::Loaded(Some(LENGTH)) })
            } else if let Some(seek) = sound.seek.take() {
                (seek, Report::Sought)
            } else if self.make() {
                continue;
            } else {
                return;
            };
            self.send(Event::Sound { number, report });
        }
    }

    fn report(&mut self, report: Report) -> Vec<Command> {
        let number = self.player.sound.as_ref().unwrap().number;
        self.send(Event::Sound { number, report })
    }

    /// The sound plays on for `seconds`, and reports every one.
    fn listen(&mut self, seconds: u32) {
        for _ in 0..seconds {
            self.now += 1_000;
            let sound = self.player.sound.as_mut().unwrap();
            assert!(sound.plays && sound.is_ready && sound.seek.is_none());
            sound.seconds += 1.0;
            let now = sound.seconds;
            self.report(Report::Time(now));
        }
    }

    // Speech: every word takes 2 seconds.

    fn speaks(&mut self) {
        self.send(Event::EnginesChanged(vec!["phonon".into()]));
    }

    fn speech(&self) -> Arc<Spoken> {
        self.machine.speeches().of(self.player.sound.as_ref().unwrap().number).unwrap()
    }

    /// The next call that makes speech runs to its end. False when there is none.
    fn make(&mut self) -> bool {
        if self.player.makes.is_empty() {
            return false;
        }
        let number = self.player.makes.remove(0);
        if let Some(speech) = self.machine.speeches().made_by(number) {
            speak(&speech, number, usize::MAX);
        }
        self.send(Event::Sound { number, report: Report::Made });
        true
    }

    /// The player has the first sound of what is spoken.
    fn speech_begins(&mut self) -> bool {
        let Taken::Sound { start, .. } = self.speech().buffer().take(None, 1) else { return false };
        let sound = self.player.sound.as_mut().unwrap();
        (sound.is_ready, sound.seconds) = (true, start as f64 / SAMPLE_RATE as f64);
        self.report(Report::Loaded(None));
        true
    }

    /// It plays to its end.
    fn end(&mut self) -> Vec<Command> {
        let sound = self.player.sound.as_mut().unwrap();
        let speech = self.machine.speeches().of(sound.number);
        let length = speech.map_or(LENGTH, |speech| speech.buffer().end().unwrap());
        (sound.seconds, sound.plays) = (length, false);
        self.report(Report::Ended)
    }

    /// The app is started again.
    fn relaunch(&mut self) {
        self.library().store().unwrap();
        self.told.0.lock().unwrap().clear();
        self.machine = Machine::new();
        self.player = Player::default();
        self.shown = Shown::default();
        self.send(Event::Launched);
        self.settle();
    }

    fn break_audio(&mut self, index: usize) {
        let AudioState::Here(file) = self.entry(index).audio else { panic!("no audio") };
        self.broken.insert(file);
    }

    // What is shown.

    fn held(&self) -> Option<usize> {
        let id = self.shown.entry?;
        Some(self.entries.iter().position(|&entry| entry == id).expect("another folder plays"))
    }

    fn reader(&self, id: ReaderId) -> &ShownReader {
        self.shown.readers.iter().find(|reader| reader.reader == id).unwrap()
    }

    fn has_mini_player(&self) -> bool {
        self.shown.state != State::Idle && !self.shown.is_preview
    }

    /// The seconds the audio of the entry would start at.
    fn saved(&self, index: usize) -> f64 {
        self.library().track(self.entries[index]).unwrap().unwrap().start.unwrap_or(0.0)
    }

    /// Where the book opens: the chapter and the place in it.
    fn book_place(&self) -> Option<(usize, u32)> {
        let place = self.library().folder(self.folder).unwrap().reading_place?;
        Some((self.entries.iter().position(|&entry| entry == place.entry).unwrap(), place.offset))
    }

    fn is_finished(&self, index: usize) -> bool {
        self.entry(index).finished_at.is_some()
    }
}

/// The engine: as many groups as `count` says, a sentence each, until enough is there.
fn speak(speech: &Spoken, number: u64, count: usize) {
    _ = speak_groups(speech, number, count, ". ");
}

/// `end` ends a group. Where it stopped, in the text and the sound of the call.
fn speak_groups(speech: &Spoken, number: u64, count: usize, end: &str) -> Option<(u32, f64)> {
    let text = speech.text_for(number)?.to_owned();
    let (mut offset, mut time) = (0, 0.0);
    for sentence in text.split_inclusive(end).take(count) {
        let mut words = vec![];
        for word in sentence.split_inclusive(' ') {
            let units = |text: &str| text.encode_utf16().count() as u32;
            let end_offset = offset + units(word.trim_end_matches([' ', '.']));
            words.push(TimedWord { start_offset: offset, end_offset, start: time, end: time + WORD });
            (offset, time) = (offset + units(word), time + WORD);
            if speech.buffer().add(number, &[0.0; WORD as usize * SAMPLE_RATE]).is_err() {
                return None;
            }
            // The first times are a little off.
            let early = TimedWord { start: time - WORD + 0.04, end: time - 0.04, ..*words.last().unwrap() };
            _ = speech.buffer().early(number, early);
        }
        if speech.buffer().complete(number, offset, words).is_err() {
            return None;
        }
    }
    Some((offset, time))
}

struct Nothing;

impl Objects for Nothing {
    fn find(&self, _: &str) -> Object {
        Object::Missing
    }
}

struct Importing;

impl ImportObserver for Importing {
    fn progress(&self, _: ImportStep, _: f64) -> bool {
        true
    }
    fn cover(&self, _: &Path) -> Option<Vec<u8>> {
        None
    }
}

fn epub(folder: &Path, chapters: &[Chapter]) -> PathBuf {
    let page = |body: &str| {
        format!(
            r#"<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>t</title></head><body>{body}</body></html>"#
        )
    };
    let id = Uuid::new_v4();
    let (mut items, mut spine, mut rows) = (String::new(), String::new(), String::new());
    let mut pages = vec![];
    for (index, chapter) in chapters.iter().enumerate() {
        items += &format!(r#"<item id="c{index}" href="c{index}.xhtml" media-type="application/xhtml+xml"/>"#);
        let linear = if *chapter == Auxiliary { r#" linear="no""# } else { "" };
        spine += &format!(r#"<itemref idref="c{index}"{linear}/>"#);
        rows += &format!(r#"<li><a href="c{index}.xhtml">Chapter {index}</a></li>"#);
        let body = if *chapter == Picture { r#"<img src="pic.png"/>"#.into() } else { format!("<p>{TEXT}</p>") };
        pages.push((format!("O/c{index}.xhtml"), page(&body)));
    }
    let package = format!(
        r#"<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">{id}</dc:identifier><dc:title>Book</dc:title><dc:language>en</dc:language></metadata><manifest>{items}<item id="pic" href="pic.png" media-type="image/png"/><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/></manifest><spine>{spine}</spine></package>"#
    );
    let container = r#"<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="O/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>"#;
    pages.push(("META-INF/container.xml".into(), container.into()));
    pages.push(("O/content.opf".into(), package));
    pages.push(("O/nav.xhtml".into(), page(&format!(r#"<nav epub:type="toc"><ol>{rows}</ol></nav>"#))));
    pages.push(("O/pic.png".into(), "picture".into()));
    let path = folder.join(format!("{id}.epub"));
    let mut archive = zip::ZipWriter::new(std::fs::File::create(&path).unwrap());
    for (name, data) in pages {
        archive.start_file(name, zip::write::SimpleFileOptions::default()).unwrap();
        archive.write_all(data.as_bytes()).unwrap();
    }
    archive.finish().unwrap();
    path
}
