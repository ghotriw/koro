//! The audio that is still to be made: a job for an entry at most, kept on this device alone (docs/phase-4.md). The store knows that
//! it is there, what for, and why it failed. Which one runs is known to `koro-work`, which does them.

use std::collections::HashMap;
use std::path::PathBuf;

use koro_book::{TextIdentity, TimedWord};
use rusqlite::Connection;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::audio::{AudioOrigin, NewAudio, is_in_book};
use crate::change::Change;
use crate::chosen::{ChosenFile, ChosenRecord, RecordingFormat};
use crate::commands::{entry, folder};
use crate::error::{Error, Result};
use crate::library::{Entry, Library};
use crate::records::{EntryRecord, FolderRecord, Speech};
use crate::store::{Json, Record, record, words};
use crate::time::Dated;

words! {
    /// What a job is for.
    JobKind {
        /// There is no audio.
        Create = "create",
        /// It is outdated.
        Replace = "replace",
        /// Whatever it is, the user wants it anew.
        Regenerate = "regenerate",
        /// There is a recording, whose words are to be found.
        Align = "align",
    }
}

/// Why a job failed. Only the user tries it again.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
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

record! {
    JobRecord in "jobs" {
        entry_id: Uuid,
        /// Random and never used again: what was made for another job is told by it.
        id: Uuid,
        kind: JobKind,
        /// Asked for by itself, and not with other chapters: it goes first.
        is_single: bool,
        /// Counts what the user asked for. Jobs that were asked for together have one number.
        asked: i64,
        /// The hash of the audio the entry had. None is one too: it had no audio.
        audio: Option<String>,
        /// The user agreed to lose the recording it is.
        loses_recording: bool,
        /// The recording to align.
        chosen: Option<Uuid>,
        /// What an entry outside a book is spoken with. A chapter has the voice of its book.
        speech: Option<Json<Speech>>,
        failure: Option<Json<JobFailure>>,
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Job {
    pub id: Uuid,
    pub entry: Uuid,
    /// Of the entry.
    pub title: String,
    pub kind: JobKind,
    pub is_single: bool,
    /// The one it is spoken with now; none for a recording.
    pub voice: Option<String>,
    pub failure: Option<JobFailure>,
}

/// All that a result depends on. It is installed only while the job would still begin with the same.
#[derive(Debug, Clone, PartialEq)]
pub struct JobInput {
    pub job: Uuid,
    pub entry: Uuid,
    pub text: TextIdentity,
    /// The hash of the audio it replaces. A recording takes the place of whatever speech there is.
    pub audio: Option<String>,
    pub task: JobTask,
}

#[derive(Debug, Clone, PartialEq)]
pub enum JobTask {
    Speak {
        speech: Speech,
        /// Of the model that speaks the voice.
        model_version: String,
    },
    Align(Recording),
}

/// A chosen file.
#[derive(Debug, Clone, PartialEq)]
pub struct Recording {
    pub id: Uuid,
    pub name: String,
    pub format: RecordingFormat,
    /// For `Library::chosen_file`.
    pub(crate) file: String,
    /// Of the source of the text, which has the directives.
    pub source_hash: String,
}

/// What was made of a `JobInput`.
pub struct Made {
    /// It is moved into the library, as that of `NewAudio`.
    pub file: PathBuf,
    pub words: Vec<TimedWord>,
}

/// The version of the model that speaks a voice, as it goes into `AudioOrigin`.
pub type Versions<'a> = &'a dyn Fn(&str) -> String;

/// The audio of a book: what it is spoken with, and what there is of each chapter.
#[derive(Debug, Clone, PartialEq)]
pub struct BookAudio {
    pub title: String,
    pub speech: Speech,
    /// Those in the flow of the book, in their order. Another one is a text of its own, with its audio in its reader.
    pub chapters: Vec<ChapterAudio>,
}

/// The audio of one entry that is read on its own.
#[derive(Debug, Clone, PartialEq)]
pub struct EntryAudio {
    pub audio: ChapterAudio,
    /// What it is spoken with: the voice of its book, that of its job, or the one of the app.
    pub speech: Speech,
    /// Of an entry outside a book the user chooses it.
    pub is_in_book: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ChapterAudio {
    pub entry: Entry,
    /// It was made with another voice, speed or model than the book has now.
    pub is_outdated: bool,
    /// "Generate" takes it.
    pub is_needed: bool,
    /// `Library::remove_audio` takes it, unless it plays.
    pub can_remove_audio: bool,
    /// "Align" takes it, and nothing speaks it.
    pub chosen: Option<ChosenFile>,
    pub job: Option<Job>,
}

fn show(job: JobRecord, entry: &EntryRecord, voice: Option<String>) -> Job {
    let title = entry.title.clone();
    let failure = job.failure.map(|failure| failure.0);
    Job { id: job.id, entry: job.entry_id, title, kind: job.kind, is_single: job.is_single, voice, failure }
}

fn show_file(chosen: ChosenRecord) -> ChosenFile {
    ChosenFile { name: chosen.name, format: chosen.format.0 }
}

/// Bound to its entry, which takes it along when it is deleted.
const TABLE: &str = "CREATE TABLE IF NOT EXISTS jobs (
    entry_id BLOB PRIMARY KEY REFERENCES entries (id) ON DELETE CASCADE,
    id BLOB NOT NULL,
    kind TEXT NOT NULL,
    is_single INTEGER NOT NULL,
    asked INTEGER NOT NULL,
    audio TEXT,
    loses_recording INTEGER NOT NULL,
    chosen BLOB,
    speech TEXT,
    failure TEXT
) STRICT;
CREATE UNIQUE INDEX IF NOT EXISTS jobs_by_id ON jobs (id)";

/// A store of before there were jobs gets their table, with nothing in it.
pub fn prepare(store: &Connection) -> Result<()> {
    Ok(store.execute_batch(TABLE)?)
}

fn is_outdated(entry: &EntryRecord, speech: &Speech, versions: Versions) -> bool {
    match entry.audio.as_ref().map(|audio| &audio.origin) {
        Some(AudioOrigin::Generated { voice, speed, model_version }) => {
            *voice != speech.voice || *speed != speech.speed || *model_version != versions(&speech.voice)
        }
        _ => false,
    }
}

/// A job that failed is not about to replace it.
pub(crate) fn can_remove_audio(entry: &EntryRecord, job: Option<&JobRecord>) -> bool {
    entry.audio_file.is_some() && job.is_none_or(|job| job.failure.is_some())
}

fn hash_of_audio(entry: &EntryRecord) -> Option<String> {
    entry.audio.as_ref().map(|audio| audio.hash.clone())
}

/// Of the recording the entry has: speech is no reason to keep another one out.
fn hash_of_recording(entry: &EntryRecord) -> Option<String> {
    hash_of_audio(entry).filter(|_| entry.has_recording())
}

/// What "Generate" for many chapters does with one: nothing where there is a recording, chosen or aligned, or audio that is current or on
/// another device.
fn kind_for(entry: &EntryRecord, is_chosen: bool, speech: &Speech, versions: Versions) -> Option<JobKind> {
    if entry.text_length == 0 || is_chosen {
        None
    } else if entry.audio.is_none() {
        Some(JobKind::Create)
    } else {
        (entry.audio_file.is_some() && is_outdated(entry, speech, versions)).then_some(JobKind::Replace)
    }
}

/// What the job would begin with now; none when it is no longer needed.
fn input(store: &Connection, job: &JobRecord, versions: Versions) -> Result<Option<JobInput>> {
    let Some(entry) = EntryRecord::find(store, job.entry_id)? else { return Ok(None) };
    let chosen = ChosenRecord::find(store, entry.id)?;
    if job.kind == JobKind::Align {
        let chosen = chosen.filter(|chosen| Some(chosen.id) == job.chosen);
        let is_needed = job.failure.is_none() && hash_of_recording(&entry) == job.audio;
        return Ok(chosen.filter(|_| is_needed).map(|ChosenRecord { id, name, file, format, .. }| JobInput {
            job: job.id,
            entry: entry.id,
            text: entry.text.0,
            audio: job.audio.clone(),
            task: JobTask::Align(Recording { id, name, file, format: format.0, source_hash: entry.source_hash }),
        }));
    }
    let Some(speech) = speech_for(store, &entry, job)? else { return Ok(None) };
    let is_needed = job.failure.is_none()
        && chosen.is_none()
        && hash_of_audio(&entry) == job.audio
        // The same file can have come back as a recording.
        && (job.loses_recording || !entry.has_recording())
        && (job.kind != JobKind::Replace || is_outdated(&entry, &speech, versions));
    Ok(is_needed.then(|| JobInput {
        job: job.id,
        entry: entry.id,
        text: entry.text.0,
        audio: job.audio.clone(),
        task: JobTask::Speak { model_version: versions(&speech.voice), speech },
    }))
}

/// None for a recording, an entry that was moved out of its book, or a book that lost its voice.
fn speech_for(store: &Connection, entry: &EntryRecord, job: &JobRecord) -> Result<Option<Speech>> {
    if job.kind == JobKind::Align {
        return Ok(None);
    }
    let folder = FolderRecord::find(store, entry.folder_id)?;
    Ok(match folder.filter(|_| job.speech.is_none()) {
        Some(book) => book.speech.map(|speech| speech.0.value),
        None => job.speech.as_ref().map(|speech| speech.0.clone()),
    })
}

fn job_with(store: &Connection, id: Uuid) -> Result<Option<JobRecord>> {
    Ok(JobRecord::select(store, "WHERE id = ?", [id])?.pop())
}

impl Change<'_> {
    /// Gives the entry a job, or raises the one it has. One that failed or that is for something else makes room.
    fn ask(&self, entry: &EntryRecord, new: JobRecord, versions: Versions) -> Result<()> {
        if let Some(mut there) = JobRecord::find(self, entry.id)?
            && (&there.speech, there.chosen) == (&new.speech, new.chosen)
            && input(self, &there, versions)?.is_some()
        {
            if new.is_single && !there.is_single {
                (there.is_single, there.asked) = (true, new.asked);
            }
            return there.save(self);
        }
        new.save(self)
    }

    /// The audio of the entry goes, and what was to take its place is still wanted.
    pub(crate) fn forget_audio_in_job(&self, entry: &EntryRecord) -> Result<()> {
        let hash = hash_of_audio(entry);
        self.execute(
            "UPDATE jobs SET audio = NULL, kind = iif(kind = 'align', kind, 'create') WHERE entry_id = ? AND audio = ?",
            (entry.id, hash),
        )?;
        Ok(())
    }

    /// A job for the chosen file of the entry; none without one. `agreed` as for `Library::align`.
    fn alignment_of(&self, entry: &EntryRecord, agreed: &[String]) -> Result<Option<JobRecord>> {
        let Some(chosen) = ChosenRecord::find(self, entry.id)? else { return Ok(None) };
        let recording = hash_of_recording(entry);
        if recording.as_ref().is_some_and(|hash| !agreed.contains(hash)) {
            return Err(Error::OtherAudio);
        }
        entry.script(self).map_err(|error| match error {
            Error::UnreadableText(reason) => Error::Directives { entry: entry.title.clone(), reason },
            other => other,
        })?;
        let job = new_job(entry, JobKind::Align, true, self.next_number()?, None);
        Ok(Some(JobRecord { audio: recording, chosen: Some(chosen.id), ..job }))
    }

    fn next_number(&self) -> Result<i64> {
        Ok(self.query_row("SELECT coalesce(max(asked), 0) + 1 FROM jobs", [], |row| row.get(0))?)
    }

    /// The number of what the folder still waits for: more of it comes with that, before the books asked for since.
    fn number_of(&self, folder: Uuid) -> Result<Option<i64>> {
        let sql = "SELECT min(asked) FROM jobs JOIN entries ON entries.id = entry_id
            WHERE folder_id = ? AND NOT is_single AND failure IS NULL";
        Ok(self.query_row(sql, [folder], |row| row.get(0))?)
    }

    fn drop_job(&self, id: Uuid) -> Result<()> {
        self.execute("DELETE FROM jobs WHERE id = ?", [id])?;
        Ok(())
    }
}

impl Library {
    /// "Generate": a job for each of the entries that has a text and no audio, or outdated audio. `app` is the voice of the app, for a
    /// book that has none yet: it keeps it from now on. An entry outside a book is spoken with it. Says how many jobs there are now of these entries.
    pub fn generate(&self, entries: &[Uuid], app: Speech, versions: Versions) -> Result<u32> {
        let app = app.normalized()?;
        self.change(|change| {
            let number = change.next_number()?;
            let mut count = 0;
            for &id in entries {
                // One can have been deleted while they were on the screen.
                let Some(entry) = EntryRecord::find(change, id)? else { continue };
                let voicing = Voicing::of(change, &entry, &app)?;
                let is_chosen = ChosenRecord::find(change, id)?.is_some();
                let Some(kind) = kind_for(&entry, is_chosen, &voicing.speech, versions) else { continue };
                let own = voicing.keep(change)?;
                let is_single = entries.len() == 1;
                let asked = if is_single { None } else { change.number_of(entry.folder_id)? };
                let job = new_job(&entry, kind, is_single, asked.unwrap_or(number), own);
                change.ask(&entry, job, versions)?;
                count += 1;
            }
            Ok(count)
        })
    }

    /// "Generate Again", and "Generate Audio…" for an entry outside a book, which is spoken with `speech`. A chapter is spoken with
    /// the voice of its book. `agreed` is the hash of the recording the user agreed to lose: any other one is `OtherAudio`, as it may be the
    /// only copy.
    pub fn generate_again(&self, id: Uuid, speech: Speech, agreed: Option<&str>, versions: Versions) -> Result<()> {
        let speech = speech.normalized()?;
        self.change(|change| {
            let entry = entry(change, id)?;
            if entry.has_recording() && hash_of_audio(&entry).as_deref() != agreed {
                return Err(Error::OtherAudio);
            }
            if ChosenRecord::find(change, id)?.is_some() {
                return Err(Error::FileIsChosen);
            }
            let own = Voicing::of(change, &entry, &speech)?.keep(change)?;
            let kind = if entry.audio.is_some() { JobKind::Regenerate } else { JobKind::Create };
            let asked = change.next_number()?;
            change.ask(&entry, new_job(&entry, kind, true, asked, own), versions)
        })
    }

    /// "Align": a job for each of the entries that has one. The others are passed over. `agreed`
    /// are the hashes of the recordings the user agreed to lose: any other one is `OtherAudio`. Directives that make no sense are an error,
    /// and then there is no job for any. Says how many jobs there are now of these entries.
    pub fn align(&self, entries: &[Uuid], agreed: &[String], versions: Versions) -> Result<u32> {
        self.change(|change| {
            let number = change.next_number()?;
            let mut count = 0;
            for &id in entries {
                let Some(entry) = EntryRecord::find(change, id)? else { continue };
                let Some(job) = change.alignment_of(&entry, agreed)? else { continue };
                let is_single = entries.len() == 1;
                let asked = if is_single { None } else { change.number_of(entry.folder_id)? };
                change.ask(&entry, JobRecord { is_single, asked: asked.unwrap_or(number), ..job }, versions)?;
                count += 1;
            }
            Ok(count)
        })
    }

    /// Play on an entry that waits for its chosen file: a job for it, if it has none. That it goes before the others is up to who does them. A job that failed
    /// is left to the user, and so is a recording that would be lost.
    pub fn align_to_listen(&self, id: Uuid, versions: Versions) -> Result<()> {
        self.change(|change| {
            let entry = entry(change, id)?;
            if hash_of_recording(&entry).is_some() || JobRecord::find(change, id)?.is_some() {
                return Ok(());
            }
            let Some(job) = change.alignment_of(&entry, &[])? else { return Ok(()) };
            change.ask(&entry, job, versions)
        })
    }

    /// The jobs of these entries go, whether they wait, run or failed.
    pub fn cancel_jobs(&self, entries: &[Uuid]) -> Result<()> {
        self.change(|change| {
            for id in entries {
                change.execute("DELETE FROM jobs WHERE entry_id = ?", [id])?;
            }
            Ok(())
        })
    }

    /// Tries one that failed again.
    pub fn retry_job(&self, entry: Uuid) -> Result<()> {
        self.change(|change| {
            change.execute("UPDATE jobs SET failure = NULL WHERE entry_id = ?", [entry])?;
            Ok(())
        })
    }

    pub fn job(&self, id: Uuid) -> Result<Option<Job>> {
        self.read(|store| {
            let Some(job) = JobRecord::find(store, id)? else { return Ok(None) };
            let entry = entry(store, id)?;
            let speech = speech_for(store, &entry, &job)?;
            Ok(Some(show(job, &entry, speech.map(|speech| speech.voice))))
        })
    }

    /// All jobs in the order they are done in: those that were asked for by themselves as they were asked for, then the
    /// chapters of a book in their order, the book that was asked for first before the others.
    pub fn jobs(&self) -> Result<Vec<Job>> {
        self.read(|store| {
            let mut jobs = vec![];
            for job in JobRecord::all(store)? {
                let entry = entry(store, job.entry_id)?;
                let voice = speech_for(store, &entry, &job)?.map(|speech| speech.voice);
                jobs.push(((!job.is_single, job.asked, entry.folder_id, entry.sort_key()), show(job, &entry, voice)));
            }
            jobs.sort_by_key(|(place, _)| *place);
            Ok(jobs.into_iter().map(|(_, job)| job).collect())
        })
    }

    /// What the job begins with, or goes on with; none when it is no longer needed or was cancelled.
    pub fn job_input(&self, job: Uuid, versions: Versions) -> Result<Option<JobInput>> {
        self.read(|store| job_with(store, job)?.map_or(Ok(None), |job| input(store, &job, versions)))
    }

    /// Ends the job without a word: what it was for is there, or nobody wants it any more. One that is needed after all stays.
    pub fn drop_job(&self, id: Uuid, versions: Versions) -> Result<()> {
        self.change(|change| {
            let Some(job) = job_with(change, id)? else { return Ok(()) };
            if job.failure.is_some() || input(change, &job, versions)?.is_some() { Ok(()) } else { change.drop_job(id) }
        })
    }

    /// The job waits for the user from now on. False, and nothing is changed, when it failed with something else than it would begin with
    /// now: `tried` is that, and none when it could not even be read.
    pub fn fail_job(
        &self,
        id: Uuid,
        tried: Option<&JobInput>,
        failure: JobFailure,
        versions: Versions,
    ) -> Result<bool> {
        self.change(|change| {
            let Some(mut job) = job_with(change, id)? else { return Ok(false) };
            if let Some(tried) = tried
                && input(change, &job, versions)?.as_ref() != Some(tried)
            {
                return Ok(false);
            }
            job.failure = Some(Json(failure));
            job.save(change)?;
            Ok(true)
        })
    }

    /// Installs what was made and ends the job with it. The file it was made of goes too. False, and nothing is changed, when it was made of something else than the
    /// job would begin with now.
    pub fn finish_job(&self, made_with: &JobInput, made: Made, versions: Versions) -> Result<bool> {
        let origin = match &made_with.task {
            JobTask::Speak { speech, model_version } => AudioOrigin::Generated {
                voice: speech.voice.clone(),
                speed: speech.speed,
                model_version: model_version.clone(),
            },
            JobTask::Align(recording) => AudioOrigin::UserFile { name: recording.name.clone() },
        };
        let new = NewAudio { file: made.file, origin, text: made_with.text.clone(), words: made.words };
        let new = self.bring_in(new)?;
        let result = self.change(|change| {
            let job = job_with(change, made_with.job)?;
            let now = job.map_or(Ok(None), |job| input(change, &job, versions))?;
            if now.as_ref() != Some(made_with) {
                // It undoes what was begun, the file that was brought in too.
                return Err(Error::OtherText);
            }
            change.install(made_with.entry, new)?;
            if let JobTask::Align(recording) = &made_with.task {
                change.execute("DELETE FROM chosen_files WHERE id = ?", [recording.id])?;
            }
            change.drop_job(made_with.job)
        });
        match result {
            Err(Error::OtherText) => Ok(false),
            result => result.map(|()| true),
        }
    }

    /// Where a file is made. What is there when the library is opened is removed.
    pub fn place_to_make(&self, name: &str) -> PathBuf {
        self.files.making.join(name)
    }

    /// Characters a second at speed 1, the median of the audio that was made. None where there is none.
    pub fn speech_pace(&self) -> Result<Option<f64>> {
        self.read(|store| {
            let mut paces: Vec<_> = EntryRecord::select(store, "WHERE audio IS NOT NULL LIMIT 60", [])?
                .into_iter()
                .filter_map(|entry| {
                    let audio = entry.audio?.0;
                    let AudioOrigin::Generated { speed, .. } = audio.origin else { return None };
                    // As the apps encode it.
                    let seconds = audio.size as f64 * 8.0 / 48_000.0;
                    let pace = f64::from(entry.text_length) / (seconds * speed);
                    (pace.is_finite() && pace > 0.0).then_some(pace)
                })
                .collect();
            paces.sort_by(f64::total_cmp);
            Ok(paces.get(paces.len() / 2).copied())
        })
    }

    /// `app` is the voice of the app, for what has none of its own.
    pub fn entry_audio(&self, id: Uuid, app: &Speech, versions: Versions) -> Result<EntryAudio> {
        let app = app.clone().normalized()?;
        self.read(|store| {
            let record = store.entry(id)?;
            let Voicing { speech, book } = Voicing::of(store, &record, &app)?;
            let job = JobRecord::find(store, id)?;
            let own = job.as_ref().and_then(|job| job.speech.as_ref()).map(|speech| speech.0.clone());
            let speech = own.unwrap_or(speech);
            let kind = store.folder(record.folder_id)?.kind;
            let chosen = ChosenRecord::find(store, id)?;
            // A recording has no voice.
            let voice = job.as_ref().filter(|job| job.kind != JobKind::Align).map(|_| speech.voice.clone());
            let audio = ChapterAudio {
                // Outside a book the voice was chosen for this text alone, and no other one makes it outdated.
                is_outdated: book.is_some() && is_outdated(&record, &speech, versions),
                is_needed: kind_for(&record, chosen.is_some(), &speech, versions).is_some(),
                can_remove_audio: can_remove_audio(&record, job.as_ref()),
                chosen: chosen.map(show_file),
                job: job.map(|job| show(job, &record, voice)),
                entry: self.show_entry(record, kind),
            };
            Ok(EntryAudio { audio, speech, is_in_book: book.is_some() })
        })
    }

    /// `app` is the voice of the app, for a book that has none of its own yet.
    pub fn book_audio(&self, book: Uuid, app: &Speech, versions: Versions) -> Result<BookAudio> {
        // As `generate` keeps it.
        let app = app.clone().normalized()?;
        self.read(|store| {
            let folder = store.folder(book)?;
            let speech = folder.speech.as_ref().map_or(app, |speech| speech.value.clone());
            let mut jobs: HashMap<_, _> = JobRecord::all(store)?.into_iter().map(|job| (job.entry_id, job)).collect();
            let mut files: HashMap<_, _> = ChosenRecord::all(store)?.into_iter().map(|it| (it.entry_id, it)).collect();
            let chapter = |record: EntryRecord| {
                let (chosen, job) = (files.remove(&record.id), jobs.remove(&record.id));
                ChapterAudio {
                    is_outdated: is_outdated(&record, &speech, versions),
                    is_needed: kind_for(&record, chosen.is_some(), &speech, versions).is_some(),
                    can_remove_audio: can_remove_audio(&record, job.as_ref()),
                    chosen: chosen.map(show_file),
                    job: job.map(|job| {
                        let own = job.speech.as_ref().map(|speech| speech.voice.clone());
                        let voice = (job.kind != JobKind::Align).then(|| own.unwrap_or_else(|| speech.voice.clone()));
                        show(job, &record, voice)
                    }),
                    entry: self.show_entry(record, folder.kind),
                }
            };
            let chapters = store
                .entries_of(book)?
                .into_iter()
                .filter(|entry| entry.is_primary && entry.text_length > 0)
                .map(chapter)
                .collect();
            Ok(BookAudio { title: folder.name.clone(), chapters, speech: speech.clone() })
        })
    }
}

/// What an entry is spoken with.
struct Voicing {
    speech: Speech,
    /// A chapter has it from its book.
    book: Option<FolderRecord>,
}

impl Voicing {
    /// `given` is for an entry outside a book, and for a book without a voice.
    fn of(store: &Connection, entry: &EntryRecord, given: &Speech) -> Result<Self> {
        let book = if is_in_book(store, entry)? { Some(folder(store, entry.folder_id)?) } else { None };
        let own = book.as_ref().and_then(|book| book.speech.as_ref()).map(|speech| speech.value.clone());
        Ok(Self { speech: own.unwrap_or_else(|| given.clone()), book })
    }

    /// There is a job for it. A book without a voice has this one for good now. Gives what the job itself has to keep.
    fn keep(self, change: &Change) -> Result<Option<Json<Speech>>> {
        let Some(mut book) = self.book else { return Ok(Some(Json(self.speech))) };
        if book.speech.is_none() {
            book.speech = Some(Json(Dated { value: self.speech, at: Some(change.now) }));
            book.save(change)?;
        }
        Ok(None)
    }
}

fn new_job(entry: &EntryRecord, kind: JobKind, is_single: bool, asked: i64, speech: Option<Json<Speech>>) -> JobRecord {
    let audio = hash_of_audio(entry);
    // `generate_again` has asked, and "Generate" passes over it.
    let loses_recording = entry.has_recording();
    let (entry_id, id) = (entry.id, Uuid::new_v4());
    JobRecord { entry_id, id, kind, is_single, asked, audio, loses_recording, chosen: None, speech, failure: None }
}
