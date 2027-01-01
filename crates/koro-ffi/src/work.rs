//! The jobs that make audio, for the apps: docs/phase-4.md says what they do.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use koro_library::{AgreedAudio, ChosenFile, Entry, JobFailure, RecordingFormat, Speech, Uuid};
use koro_work::{Conversion, JobState, Work};

use crate::library::{KoroLibrary, LibraryError};
use crate::speech::KoroModels;

type Result<T> = std::result::Result<T, LibraryError>;

/// What the system could not do, in its own words.
#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum EncoderError {
    #[error("{reason}")]
    Failed { reason: String },
}

impl From<uniffi::UnexpectedUniFFICallbackError> for EncoderError {
    fn from(error: uniffi::UnexpectedUniFFICallbackError) -> Self {
        Self::Failed { reason: error.reason }
    }
}

/// What the work needs of the system, called on the thread of `KoroWork.work`. The engine is busy meanwhile: nothing here calls
/// `KoroModels.arrived`, `load` or `delete_model`, or waits for them, since they wait for the engine.
#[uniffi::export(with_foreign)]
pub trait WorkTools: Send + Sync {
    /// Bytes on the device; none when it does not say.
    fn free_space(&self) -> Option<u64>;
    /// Begins an MP4 file of mono speech, 24 kHz, in AAC with 48 kbit/s.
    fn encoder(&self, file: PathBuf) -> std::result::Result<Arc<dyn SpeechEncoder>, EncoderError>;
    /// Begins `to`, the final file of the recording `from`: an MP4 file in AAC-LC, whatever the recording is. One that is so already, with no more bits
    /// or channels than wanted, is copied. HE-AAC never is: the aligner cannot read it.
    fn converter(
        &self,
        from: PathBuf,
        to: PathBuf,
        conversion: Conversion,
    ) -> std::result::Result<Arc<dyn RecordingConverter>, EncoderError>;
    /// For the screen, once for each percent.
    fn progress(&self, entry: Uuid, percent: u8);
}

/// A recording that is being converted, a piece with each call: whoever wants to listen waits for one piece at most. After the last `step`, an error or
/// `cancel` nothing follows.
#[uniffi::export(with_foreign)]
pub trait RecordingConverter: Send + Sync {
    /// The length of the final file in seconds, as far as it is known.
    fn seconds(&self) -> f64;
    /// Bytes of the final file when it is a copy of the recording.
    fn copy_size(&self) -> Option<u64>;
    /// Converts some seconds more, for less than a second, and says how much is done, 0 to 1. None once the file is whole.
    fn step(&self) -> std::result::Result<Option<f64>, EncoderError>;
    /// Its file is removed after this.
    fn cancel(&self);
}

/// How the audio of an entry is made of a recording.
#[uniffi::remote(Record)]
pub struct Conversion {
    /// Seconds of its start to leave out.
    pub skip: f64,
    pub format: RecordingFormat,
}

/// The app keeps the last two in its settings.
#[uniffi::remote(Record)]
pub struct RecordingFormat {
    /// How much faster than the recording, 0.5 to 2, at the same pitch.
    pub tempo: f64,
    /// Bits a second.
    pub bit_rate: u32,
    /// Two channels stay two. Otherwise they become one.
    pub is_stereo: bool,
}

/// A recording that waits to be aligned, or is being aligned.
#[uniffi::remote(Record)]
pub struct ChosenFile {
    pub name: String,
    pub format: RecordingFormat,
}

/// Audio that the user agreed to lose: what they were asked about, and no other one.
#[uniffi::remote(Record)]
pub struct AgreedAudio {
    pub entry: Uuid,
    /// Its `audio_hash`.
    pub hash: String,
    /// They were told that it is a recording, or that it was generated.
    pub is_recording: bool,
}

/// A file that is being encoded. It can rest for hours between two calls. After `finish` or `cancel` nothing follows.
#[uniffi::export(with_foreign)]
pub trait SpeechEncoder: Send + Sync {
    /// 32-bit floats, little-endian.
    fn append(&self, samples: Vec<u8>) -> std::result::Result<(), EncoderError>;
    /// The file is whole then, and every sample is heard at its time.
    fn finish(&self) -> std::result::Result<(), EncoderError>;
    /// Its file is removed after this.
    fn cancel(&self);
}

struct Tools(Arc<dyn WorkTools>);

impl koro_work::Tools for Tools {
    fn free_space(&self) -> Option<u64> {
        self.0.free_space()
    }
    fn encoder(&self, file: &Path) -> std::result::Result<Box<dyn koro_work::Encoder>, String> {
        match self.0.encoder(file.into()) {
            Ok(encoder) => Ok(Box::new(Encoder(encoder))),
            Err(error) => Err(error.to_string()),
        }
    }
    fn converter(
        &self,
        from: &Path,
        to: &Path,
        conversion: &Conversion,
    ) -> std::result::Result<Box<dyn koro_work::Converter>, String> {
        match self.0.converter(from.into(), to.into(), *conversion) {
            Ok(converter) => Ok(Box::new(Converter(converter))),
            Err(error) => Err(error.to_string()),
        }
    }
    fn progress(&self, entry: Uuid, percent: u8) {
        self.0.progress(entry, percent);
    }
}

struct Converter(Arc<dyn RecordingConverter>);

impl koro_work::Converter for Converter {
    fn seconds(&self) -> f64 {
        self.0.seconds()
    }
    fn copy_size(&self) -> Option<u64> {
        self.0.copy_size()
    }
    fn step(&mut self) -> std::result::Result<Option<f64>, String> {
        self.0.step().map_err(|error| error.to_string())
    }
    fn cancel(&mut self) {
        self.0.cancel();
    }
}

struct Encoder(Arc<dyn SpeechEncoder>);

impl koro_work::Encoder for Encoder {
    fn append(&mut self, samples: &[f32]) -> std::result::Result<(), String> {
        let bytes = samples.iter().flat_map(|sample| sample.to_le_bytes()).collect();
        self.0.append(bytes).map_err(|error| error.to_string())
    }
    fn finish(&mut self) -> std::result::Result<(), String> {
        self.0.finish().map_err(|error| error.to_string())
    }
    fn cancel(&mut self) {
        self.0.cancel();
    }
}

#[uniffi::remote(Enum)]
pub enum JobState {
    /// Its turn comes, or it goes on after the user has listened.
    Waiting,
    Working {
        percent: u8,
    },
    /// The model it needs is not here: `phonon` or `aligner`.
    NoModel {
        model: String,
    },
    Failed(JobFailure),
}

#[uniffi::remote(Enum)]
pub enum JobFailure {
    /// The text has no words.
    NothingToSay,
    /// The recording does not say this text.
    OtherRecording,
    /// The directives of the text make no sense, for this reason.
    Directives(String),
    /// Bytes that have to be free.
    NoSpace {
        needed: u64,
    },
    Other(String),
}

/// The audio of a book: what it is spoken with, and what there is of each chapter.
#[derive(uniffi::Record)]
pub struct BookAudio {
    pub title: String,
    pub speech: Speech,
    /// Those in the flow of the book, in their order. Another one is a text of its own.
    pub chapters: Vec<ChapterAudio>,
}

/// The audio of one entry that is read on its own.
#[derive(uniffi::Record)]
pub struct EntryAudio {
    pub audio: ChapterAudio,
    /// What it is spoken with: the voice of its book, that of its job, or the one of the app.
    pub speech: Speech,
    /// Of an entry outside a book the user chooses it.
    pub is_in_book: bool,
}

#[derive(uniffi::Record)]
pub struct ChapterAudio {
    pub entry: Entry,
    /// It was made with another voice, speed or model than the book has now.
    pub is_outdated: bool,
    /// "Generate" takes it.
    pub is_needed: bool,
    /// `remove_audio` takes it, unless it plays.
    pub can_remove_audio: bool,
    /// "Align" takes it, and nothing speaks it.
    pub chosen: Option<ChosenFile>,
    pub job: Option<JobState>,
}

#[derive(uniffi::Record)]
pub struct WorkToDo {
    /// Those that can be done. The first need not be the next: one that was interrupted, or that somebody waits to hear, comes before it.
    pub jobs: Vec<JobToDo>,
    /// Speech is made for somebody who listens, and nothing else until then.
    pub waits_for_listener: bool,
}

#[derive(uniffi::Record)]
pub struct JobToDo {
    pub entry: Uuid,
    pub title: String,
}

/// Makes audio, one job after the other: one for a library, for as long as the app has it open.
#[derive(uniffi::Object)]
pub struct KoroWork {
    library: Arc<KoroLibrary>,
    models: Arc<KoroModels>,
    work: Work,
}

#[uniffi::export]
impl KoroWork {
    #[uniffi::constructor]
    pub fn new(library: Arc<KoroLibrary>, models: Arc<KoroModels>) -> Self {
        Self { library, models, work: Work::default() }
    }

    /// Does the next job, on a thread for these calls alone: it takes minutes. True: call it again. False: there is nothing to do
    /// now, or another call works. Call it again when the library tells of `jobs`, a model came, an answer of the player says that speech is wanted no more, or
    /// the app is back from the background. An error is one of the library.
    pub fn work(&self, tools: Arc<dyn WorkTools>) -> Result<bool> {
        Ok(self.work.work(&self.library.0, &self.models.0, &Tools(tools))?)
    }

    /// In the background of iOS nothing is done. Returns at once; what runs stops soon and goes on later.
    pub fn set_paused(&self, is_paused: bool) {
        self.work.set_paused(is_paused);
    }

    /// What keeps an app alive in the background, with what it shows of it.
    pub fn to_do(&self) -> Result<WorkToDo> {
        let jobs = self.work.to_do(&self.library.0, &self.models.0)?;
        let jobs = jobs.into_iter().map(|job| JobToDo { entry: job.entry, title: job.title }).collect();
        Ok(WorkToDo { jobs, waits_for_listener: self.models.0.engine().is_wanted() })
    }

    /// Frees the memory of the model, a minute after the last `work` found nothing to do. False while somebody speaks or listens: then it is
    /// up to who that is.
    pub fn unload_model(&self) -> bool {
        self.models.0.engine().unload()
    }

    /// `app` is the voice of the app, for a book that has none of its own yet.
    pub fn book_audio(&self, book: Uuid, app: Speech) -> Result<BookAudio> {
        let page = self.library.0.book_audio(book, &app, &self.versions())?;
        Ok(BookAudio {
            title: page.title,
            speech: page.speech,
            chapters: page.chapters.into_iter().map(|it| self.show(it)).collect(),
        })
    }

    /// The audio of an entry that is read on its own. `app` is the voice of the app, for what has none.
    pub fn entry_audio(&self, entry: Uuid, app: Speech) -> Result<EntryAudio> {
        let found = self.library.0.entry_audio(entry, &app, &self.versions())?;
        Ok(EntryAudio { audio: self.show(found.audio), speech: found.speech, is_in_book: found.is_in_book })
    }

    /// "Generate": for each of the entries that has a text and no audio, or outdated audio. The others are passed over. Says how
    /// many it is made for.
    pub fn generate(&self, entries: Vec<Uuid>, app: Speech) -> Result<u32> {
        Ok(self.library.0.generate(&entries, app, &self.versions())?)
    }

    /// "Generate Again", and "Generate Audio…" for an entry outside a book, which is spoken with `speech`; a chapter with the voice of
    /// its book. A recording may be the only copy: ask first, and give its `audio_hash` as `agreed`. When another one came
    /// meanwhile it is `OtherAudio`.
    pub fn generate_again(&self, entry: Uuid, speech: Speech, agreed: Option<String>) -> Result<()> {
        Ok(self.library.0.generate_again(entry, speech, agreed.as_deref(), &self.versions())?)
    }

    /// Copies a recording of the user's for this entry, which takes as long as the file is large. It is not aligned yet. What was chosen
    /// before goes, and so does a job of the entry. `name` is what the user knows the file by, and `free` the space on the device.
    pub fn choose_file(
        &self,
        entry: Uuid,
        file: PathBuf,
        name: String,
        format: RecordingFormat,
        free: Option<u64>,
    ) -> Result<()> {
        Ok(self.library.0.choose_file(entry, &file, &name, format, free)?)
    }

    /// "Use the Book's Voice": the chosen file goes, and the audio of the entry stays.
    pub fn forget_file(&self, entry: Uuid) -> Result<()> {
        Ok(self.library.0.forget_file(entry)?)
    }

    /// "Align": for each of the entries that has a chosen file. The others are passed over. A
    /// recording an entry has may be the only copy: ask first, and give its `audio_hash` in `agreed`. Any other one is `OtherAudio`. A mistake in the
    /// directives of a text is an error that names it, and nothing is begun. Says how many recordings it is.
    pub fn align(&self, entries: Vec<Uuid>, agreed: Vec<String>) -> Result<u32> {
        Ok(self.library.0.align(&entries, &agreed, &self.versions())?)
    }

    /// Play where the player waits for a `File`: whenever it is shown as wanted there and was not before. The file is aligned before all others for as long as the user waits. It does nothing
    /// for a job that failed or an entry that has another recording: there the user has to say so.
    pub fn align_to_listen(&self, entry: Uuid) -> Result<()> {
        Ok(self.library.0.align_to_listen(entry, &self.versions())?)
    }

    /// Ask first, and say what the user was asked about: audio that came meanwhile stays. So does that of `playing`, the entry the
    /// player holds while it is wanted. It goes from all devices. Says of how many.
    pub fn remove_audio(&self, agreed: Vec<AgreedAudio>, playing: Option<Uuid>) -> Result<u32> {
        Ok(self.library.0.remove_audio(&agreed, playing)?)
    }

    pub fn cancel(&self, entries: Vec<Uuid>) -> Result<()> {
        Ok(self.library.0.cancel_jobs(&entries)?)
    }

    /// Tries one that failed again.
    pub fn retry(&self, entry: Uuid) -> Result<()> {
        Ok(self.library.0.retry_job(entry)?)
    }
}

impl KoroWork {
    fn show(&self, chapter: koro_library::ChapterAudio) -> ChapterAudio {
        ChapterAudio {
            job: chapter.job.map(|job| self.work.state(&job, &self.models.0)),
            entry: chapter.entry,
            is_outdated: chapter.is_outdated,
            is_needed: chapter.is_needed,
            can_remove_audio: chapter.can_remove_audio,
            chosen: chapter.chosen,
        }
    }

    fn versions(&self) -> impl Fn(&str) -> String {
        |voice| self.models.0.version_for(voice)
    }
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::sync::Mutex;

    use koro_library::{AudioState, FolderProperties, Library};
    use koro_playback::{Button, Event, Place, ReaderEvent, Source};
    use koro_speech::{Error, Flow, Speaker, TimedWord, Unit};
    use koro_work::{Models, Pack, SpeechEngine};

    use super::*;
    use crate::player::KoroPlayer;

    type Happens = Arc<Mutex<Option<Box<dyn FnOnce() + Send>>>>;

    /// A group for every word, and what happens before the third one.
    struct Fake(Happens);

    impl Speaker for Fake {
        fn speak(
            &mut self,
            text: &str,
            _: &str,
            _: f64,
            give: &mut dyn FnMut(koro_speech::Speech) -> Flow,
        ) -> std::result::Result<(), Error> {
            let mut offset = 0;
            for (index, word) in text.split_inclusive(' ').enumerate() {
                let action = if index == 2 { self.0.lock().unwrap().take() } else { None };
                action.into_iter().for_each(|action| action());
                let end_offset = offset + word.trim_end().len() as u32;
                let words = vec![TimedWord { start_offset: offset, end_offset, start: 0.0, end: 0.1 }];
                offset += word.len() as u32;
                if give(koro_speech::Speech::Sound(&[index as f32; 10])).is_break()
                    || give(koro_speech::Speech::Group { end: offset, words }).is_break()
                {
                    break;
                }
            }
            Ok(())
        }
    }

    /// The system, which writes what it gets.
    #[derive(Default)]
    struct System {
        bytes: Mutex<Vec<u8>>,
        file: Mutex<PathBuf>,
    }

    struct Tools(Arc<System>);

    impl WorkTools for Tools {
        fn free_space(&self) -> Option<u64> {
            None
        }
        fn encoder(&self, file: PathBuf) -> std::result::Result<Arc<dyn SpeechEncoder>, EncoderError> {
            *self.0.file.lock().unwrap() = file;
            Ok(self.0.clone())
        }
        fn converter(
            &self,
            from: PathBuf,
            to: PathBuf,
            _: Conversion,
        ) -> std::result::Result<Arc<dyn RecordingConverter>, EncoderError> {
            fs::copy(from, to).unwrap();
            Ok(self.0.clone())
        }
        fn progress(&self, _: Uuid, _: u8) {}
    }

    impl SpeechEncoder for System {
        fn append(&self, samples: Vec<u8>) -> std::result::Result<(), EncoderError> {
            self.bytes.lock().unwrap().extend(samples);
            Ok(())
        }
        fn finish(&self) -> std::result::Result<(), EncoderError> {
            fs::write(&*self.file.lock().unwrap(), &*self.bytes.lock().unwrap()).unwrap();
            Ok(())
        }
        fn cancel(&self) {}
    }

    impl RecordingConverter for System {
        fn seconds(&self) -> f64 {
            1.0
        }
        fn copy_size(&self) -> Option<u64> {
            None
        }
        fn step(&self) -> std::result::Result<Option<f64>, EncoderError> {
            Ok(None)
        }
        fn cancel(&self) {}
    }

    /// The jobs leave the engine to who listens, and the answer says when they can go on.
    #[test]
    fn a_job_waits_for_the_listener() {
        let root = tempfile::tempdir().unwrap();
        let library = Library::open(&root.path().join("Library")).unwrap();
        let new = FolderProperties { name: "Mine".into(), icon: "star".into(), continuous_playback: true };
        let folder = library.add_folder(new, None, None).unwrap();
        let entry = library.add_entry(folder, "One".into(), "alpha beta gamma delta", None).unwrap();
        let other = library.add_entry(folder, "Two".into(), "one two", None).unwrap();
        let place = Place { entry: other, offset: 0, text: library.entry(other).unwrap().text };
        let library = Arc::new(KoroLibrary(library));

        let happens: Happens = Arc::default();
        let speaks = happens.clone();
        let engine = SpeechEngine::new(&[Unit::Cpu], move |_, _| Ok(Box::new(Fake(speaks.clone()))));
        fs::create_dir_all(root.path().join("Models/phonon")).unwrap();
        let models = Models::open(root.path().join("Models"), Pack::all(), Arc::new(engine));
        let models = Arc::new(KoroModels(models));
        let player = Arc::new(KoroPlayer::new(library.clone(), models.clone()));
        let work = KoroWork::new(library.clone(), models);
        let event = ReaderEvent::Opened { book: None, place, is_chosen: false };
        player.handle(Event::Reader { reader: 1, event });
        let press = |player: &KoroPlayer, button| player.handle(Event::Button { from: Source::Reader(1), button });

        let system = Arc::new(System::default());
        let tools = || Arc::new(Tools(system.clone()));
        let speech = Speech { voice: "phonon:Teddy".into(), speed: 1.0 };
        let state = || work.entry_audio(entry, speech.clone()).unwrap().audio.job;
        work.generate_again(entry, speech.clone(), None).unwrap();
        let listener = player.clone();
        *happens.lock().unwrap() = Some(Box::new(move || {
            assert!(press(&listener, Button::Play).wants_speech);
        }));
        assert!(!work.work(tools()).unwrap());
        assert_eq!(state(), Some(JobState::Waiting));
        assert!(!work.work(tools()).unwrap());
        assert!(!press(&player, Button::Pause).wants_speech);
        while work.work(tools()).unwrap() {}
        assert_eq!(state(), None);
        assert!(matches!(library.0.entry(entry).unwrap().audio, AudioState::Here(_)));
        // Each word once: the third was dropped with its call, and is the first of the next.
        let samples = system
            .bytes
            .lock()
            .unwrap()
            .chunks(4)
            .map(|it| it.try_into().unwrap())
            .map(f32::from_le_bytes)
            .collect::<Vec<_>>();
        assert_eq!(samples, [[0.0; 10], [1.0; 10], [0.0; 10], [1.0; 10]].concat());
        assert_eq!(library.0.words(entry).unwrap().len(), 4);
    }
}
