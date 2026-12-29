//! What a player asks of the library, each read whole at one moment.

use std::path::PathBuf;

use koro_book::{TextIdentity, TimedWord};
use uuid::Uuid;

use crate::chosen::ChosenRecord;
use crate::commands::entries_of;
use crate::error::Result;
use crate::library::{Library, ReadingPlace, reading_place};
use crate::position::{self, heard_place, reach_end, resume_time};
use crate::recent::Reading;
use crate::records::*;
use crate::store::Record;
use crate::time::Time;

/// An entry as it is played.
#[derive(Debug, Clone, PartialEq)]
pub struct Track {
    pub id: Uuid,
    pub folder: Uuid,
    pub title: String,
    /// It is a chapter, and its folder a book.
    pub in_book: bool,
    /// False for a chapter outside the flow of its book.
    pub is_primary: bool,
    /// What follows in the folder plays without being asked for.
    pub plays_on: bool,
    pub text: TextIdentity,
    pub text_length: u32,
    pub audio: TrackAudio,
    /// The user chose a recording for it, which is not aligned yet.
    pub has_chosen_file: bool,
    /// The voice of the book, when it has one.
    pub speech: Option<Speech>,
    /// Names the audio, for `Progress::Listened`.
    pub audio_hash: Option<String>,
    /// The words of the audio; none when they are of another text.
    pub words: Vec<TimedWord>,
    /// The words cover the text to its end.
    words_reach_end: bool,
    /// Where the audio goes on, in seconds; none for its beginning.
    pub start: Option<f64>,
    pub at: Whereabouts,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TrackAudio {
    None,
    Here(PathBuf),
    /// The file should be here and is not.
    Lost,
    /// Another device has it.
    Missing,
    /// The user freed its space.
    Freed,
}

/// Where the user is in an entry and in its book, with the dates: another date is another place, noted or stored.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Whereabouts {
    /// The place in the text of the entry.
    pub place: Option<(u32, Time)>,
    /// When it was listened to last.
    pub listened_at: Option<Time>,
    /// The place in the book.
    pub book: Option<(ReadingPlace, Time)>,
}

/// An entry among those that play one after the other.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QueueItem {
    pub id: Uuid,
    pub is_primary: bool,
    /// False for a chapter such as a page with only a picture: there is nothing to speak.
    pub has_text: bool,
    /// The file of its audio, when it is here.
    pub file: Option<PathBuf>,
}

impl Track {
    pub fn file(&self) -> Option<&PathBuf> {
        if let TrackAudio::Here(file) = &self.audio { Some(file) } else { None }
    }

    /// The place in the text once `seconds` of the audio were heard; none without words.
    pub fn offset_at(&self, seconds: f64, duration: Option<f64>) -> Option<u32> {
        heard_place(seconds, duration, &self.words, self.text_length, || self.words_reach_end)
    }

    /// Whether `offset` is in the rest of a text whose words stop before its end.
    pub fn is_untimed(&self, offset: u32) -> bool {
        !self.words_reach_end && self.words.iter().all(|word| word.end_offset <= offset)
    }

    /// Whether `seconds` is in the sound of that rest.
    pub fn is_after_words(&self, seconds: f64) -> bool {
        !self.words_reach_end && self.words.last().is_some_and(|word| word.end <= seconds)
    }

    /// Whether it is spoken when it is played: a chapter whenever its file is not here, and another text only when it never
    /// had audio. One with a recording that waits to be aligned is not.
    pub fn is_spoken(&self) -> bool {
        let is_missed = self.in_book || self.audio == TrackAudio::None;
        self.file().is_none() && !self.has_chosen_file && self.text_length > 0 && is_missed
    }

    /// When the word at `offset` is spoken, or the nearest one.
    pub fn time_of(&self, offset: u32) -> Option<f64> {
        position::time_of(offset, &self.words)
    }

    /// Where the audio goes on for a place in the text: the start of a chapter is the start of its audio, whether or not a
    /// pause comes before the first word.
    pub fn resume_time(&self, offset: u32) -> Option<f64> {
        resume_time(offset, &self.words, self.in_book)
    }
}

impl Library {
    /// The entry to be played; none when it was deleted.
    pub fn track(&self, id: Uuid) -> Result<Option<Track>> {
        self.read(|store| {
            let Some(record) = store.find_entry(id)? else { return Ok(None) };
            let folder = store.folder(record.folder_id)?;
            let in_book = folder.kind == FolderKind::Book;
            let words = record.words(store)?;
            // Only then does anybody ask.
            let words_reach_end = !words.is_empty() && reach_end(&words, &record.projection(store)?);
            let position = record.position();
            let audio_hash = record.audio.as_ref().map(|audio| audio.hash.clone());
            let start =
                audio_hash.as_ref().and_then(|audio| position.start(audio, in_book, &words, record.text_length));
            let audio = match (&record.audio, &record.audio_file) {
                (None, _) => TrackAudio::None,
                (Some(_), Some(name)) => Some(self.files.audio.join(name))
                    .filter(|file| file.exists())
                    .map_or(TrackAudio::Lost, TrackAudio::Here),
                (Some(_), None) if record.audio_is_freed => TrackAudio::Freed,
                (Some(_), None) => TrackAudio::Missing,
            };
            Ok(Some(Track {
                id,
                folder: folder.id,
                in_book,
                is_primary: record.is_primary,
                plays_on: folder.continuous_playback.value,
                audio,
                has_chosen_file: ChosenRecord::find(store, id)?.is_some(),
                speech: folder.speech.as_ref().filter(|_| in_book).map(|speech| speech.value.clone()),
                audio_hash,
                words,
                words_reach_end,
                start,
                at: whereabouts(store, &record, &folder)?,
                title: record.title,
                text: record.text.0,
                text_length: record.text_length,
            }))
        })
    }

    /// The text of the entry, to be spoken; none when it was deleted.
    pub fn text(&self, id: Uuid) -> Result<Option<(TextIdentity, String)>> {
        self.read(|store| {
            let Some(record) = store.find_entry(id)? else { return Ok(None) };
            Ok(Some((record.text.0.clone(), record.projection(store)?.text().into())))
        })
    }

    /// Where the user is in the entry; none when it was deleted.
    pub fn whereabouts(&self, id: Uuid) -> Result<Option<Whereabouts>> {
        self.read(|store| {
            let Some(record) = store.find_entry(id)? else { return Ok(None) };
            whereabouts(store, &record, &store.folder(record.folder_id)?).map(Some)
        })
    }

    /// The entries of a folder in the order they play; none when it was deleted.
    pub fn queue(&self, folder: Uuid) -> Result<Vec<QueueItem>> {
        self.read(|store| {
            let item = |record: EntryRecord| QueueItem {
                id: record.id,
                is_primary: record.is_primary,
                has_text: record.text_length > 0,
                file: record.audio_file.map(|name| self.files.audio.join(name)).filter(|file| file.exists()),
            };
            Ok(entries_of(store, folder)?.into_iter().map(item).collect())
        })
    }
}

fn whereabouts(store: &Reading, record: &EntryRecord, folder: &FolderRecord) -> Result<Whereabouts> {
    let position = record.position();
    let book = reading_place(store, folder)?.zip(folder.reading_place.as_ref().map(|stored| stored.place.at));
    Ok(Whereabouts {
        place: position.place.map(|place| (place.offset, place.at)),
        listened_at: position.listened.map(|listened| listened.at),
        book: book.filter(|_| folder.kind == FolderKind::Book),
    })
}
