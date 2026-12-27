//! Entries. One is taken with its text and the timings of its audio, or stays as it is. Missing audio holds back nothing,
//! except where it replaces audio that is here: that plays until the other has come.

use std::collections::{HashMap, HashSet};

use koro_book::{TextEdit, TextProjection};
use uuid::Uuid;

use super::{Merge, Need, Object, is_later};
use crate::audio::{is_in_book, project};
use crate::error::{Error, Result};
use crate::records::*;
use crate::store::{Json, Record};
use crate::timings::{self, WordTiming};

/// What becomes of the entry's audio.
enum NewAudio {
    /// The recording here stays, with these timings of the new text.
    Kept(Vec<WordTiming>),
    Removed,
    /// Theirs, with the name of its file when that is here now. `json` are the timings as they came, unless they are the
    /// ones that are here.
    Theirs {
        words: Vec<WordTiming>,
        json: Option<Vec<u8>>,
        file: Option<String>,
    },
}

/// What becomes of the recording here when another copy of the entry is taken.
enum Fate {
    GivesWay,
    Stays(Vec<WordTiming>),
    /// It can stay with neither their text nor their audio, so the entry stays as it is.
    Blocks,
}

impl EntryRecord {
    /// Takes the folder another device has it in, if it was moved there later, with its order there. In one folder the
    /// later order.
    pub(super) fn take_place(&mut self, theirs: &Self) {
        let place = theirs.folder_place().cmp(&self.folder_place());
        let order = |record: &Self| (record.sort_order.at, record.sort_order.id);
        if place.is_gt() || place.is_eq() && order(theirs) > order(self) {
            (self.moved_at, self.folder_id) = theirs.folder_place();
            self.sort_order = theirs.sort_order.clone();
        }
    }

    /// The user deleted or replaced the recording this entry has on the other device, once more than is known here.
    fn recording_is_deleted_by(&self, theirs: &Self) -> bool {
        let Some(hash) = audio_hash(self).filter(|_| self.has_recording()) else { return false };
        let times = |entry: &Self| entry.deleted_recordings.iter().filter(|other| *other == hash).count();
        audio_hash(theirs) != Some(hash) && times(theirs) > times(self)
    }

    /// A recording deleted several times counts as often as either copy says. In one order: which came first says nothing.
    fn merge_deleted_recordings(&mut self, theirs: &Self) {
        let mut missing = theirs.deleted_recordings.0.clone();
        for hash in &self.deleted_recordings.0 {
            if let Some(index) = missing.iter().position(|other| other == hash) {
                missing.remove(index);
            }
        }
        self.deleted_recordings.append(&mut missing);
        self.deleted_recordings.sort();
    }
}

impl Merge<'_, '_> {
    /// `left` are the folders that are here after the merge.
    pub(super) fn merge_entries(
        &mut self,
        remote: &HashMap<Uuid, EntryRecord>,
        deletions: &HashMap<Uuid, Tombstone>,
        left: &HashSet<Uuid>,
    ) -> Result<()> {
        let mut here = HashSet::new();
        for mut mine in EntryRecord::all(self.change)? {
            here.insert(mine.id);
            let Some(theirs) = remote.get(&mine.id) else {
                if deletions.get(&mine.id).is_some_and(|deletion| deletion.deletes(mine.standing()))
                    // A chapter is never deleted apart from its book.
                    && !FolderRecord::find(self.change, mine.folder_id)?.is_some_and(|f| f.is_imported_book())
                {
                    self.change.remove_entry(&mut mine)?;
                }
                continue;
            };
            // Not a folder that is gone here: the other device puts the entry back when it takes the deletion.
            self.merge_entry_or_leave(mine, theirs, left.contains(&theirs.folder_id))?;
        }
        for theirs in remote.values() {
            // In a folder that is deleted here it is not taken: the other device deletes it too.
            if here.contains(&theirs.id) || self.waiting.contains(&theirs.id) || !left.contains(&theirs.folder_id) {
                continue;
            }
            let deletion = Tombstone::find(self.change, theirs.id)?;
            if !deletion.is_some_and(|deletion| deletion.deletes(theirs.standing())) {
                self.add_entry(theirs)?;
            }
        }
        Ok(())
    }

    /// A text or timings that cannot be read here hold back their own entry only. They are read before anything is changed.
    pub(super) fn merge_entry_or_leave(
        &mut self,
        mine: EntryRecord,
        theirs: &EntryRecord,
        takes_place: bool,
    ) -> Result<()> {
        match self.merge_entry(mine, theirs, takes_place) {
            Err(Error::DamagedText | Error::MissingText | Error::UnusableTimings) => Ok(()),
            result => result,
        }
    }

    fn merge_entry(&mut self, mut mine: EntryRecord, theirs: &EntryRecord, takes_place: bool) -> Result<()> {
        let before = mine.clone();
        if takes_place {
            mine.take_place(theirs);
        }
        if is_later(theirs, &mine) {
            self.take_entry(&mut mine, theirs)?;
        } else {
            if mine.recording_is_deleted_by(theirs) {
                // The text here stays, and the recording was deleted or replaced there. Once this device knows of that, nobody
                // could tell it again.
                mine.remove_audio(self.change)?;
                mine.mark_updated(self.change.now);
            }
            // Also of one rank: they raise no version.
            mine.merge_deleted_recordings(theirs);
        }
        let position = mine.position();
        self.take_position(&mut mine, theirs);
        if mine.position() != position {
            mine.keep_place(self.change, false)?;
        }
        mine.finished.merge(&theirs.finished);
        mine.audio_source.merge(&theirs.audio_source);
        self.find_missing_audio(&mut mine, theirs)?;
        if mine != before {
            mine.save(self.change)?;
        }
        Ok(())
    }

    /// A new entry, or one that comes back.
    fn add_entry(&mut self, theirs: &EntryRecord) -> Result<()> {
        let source = self.content(&theirs.source_hash);
        let words = match &theirs.audio {
            Some(audio) => self.content(&audio.timings_hash).map(Some),
            None => Some(None),
        };
        let (Some(source), Some(words)) = (source, words) else {
            self.waiting.insert(theirs.id);
            return Ok(());
        };
        let is_added = match project(theirs.kind, &source) {
            Ok(text) => self.store_entry(theirs, &source, &text, words.as_deref())?,
            Err(_) => false,
        };
        if !is_added {
            self.waiting.insert(theirs.id);
            return Ok(());
        }
        if let Some(mut mine) = EntryRecord::find(self.change, theirs.id)? {
            self.find_missing_audio(&mut mine, theirs)?;
            mine.save(self.change)?;
        }
        Ok(())
    }

    /// Stores a record that was not here, its audio still missing. False, with nothing stored, when its timings do not fit
    /// its text.
    pub(super) fn store_entry(
        &mut self,
        theirs: &EntryRecord,
        source: &[u8],
        text: &TextProjection,
        words: Option<&[u8]>,
    ) -> Result<bool> {
        let mut entry = theirs.clone();
        if let (Some(audio), Some(words)) = (&theirs.audio, words)
            && !timings::decode(words).is_ok_and(|words| fits(audio, &words, text))
        {
            return Ok(false);
        }
        // An offset made in another text means nothing here.
        entry.place.take_if(|place| place.text != text.identity());
        entry.set_source(self.change, source, text)?;
        if let Some(words) = words {
            entry.store_words(self.change, words)?;
            entry.keep_place(self.change, false)?;
        }
        entry.save(self.change)?;
        self.drop_tombstone(entry.id)?;
        Ok(true)
    }

    /// Takes a later record. All or nothing: when something is missing or does not fit, the entry keeps its version, so
    /// the next merge asks again.
    fn take_entry(&mut self, mine: &mut EntryRecord, theirs: &EntryRecord) -> Result<()> {
        // Imported content does not change: a chapter keeps the document it has.
        let takes_text = mine.kind == ContentKind::Markdown
            && theirs.kind == ContentKind::Markdown
            && mine.source_hash != theirs.source_hash;
        // Unless all goes well.
        if takes_text {
            self.waiting.insert(mine.id);
        }
        let old = mine.projection(self.change)?;
        let mut source = None;
        let mut text = old.clone();
        if takes_text {
            let Some(found) = self.content(&theirs.source_hash) else { return Ok(()) };
            let Ok(projection) = project(mine.kind, &found) else { return Ok(()) };
            (source, text) = (Some(found), projection);
        }
        let Some(audio) = self.new_audio(mine, theirs, &old, &text)? else { return Ok(()) };
        self.waiting.remove(&mine.id);

        // While the audio, the timings and the text here still belong together.
        mine.keep_place(self.change, false)?;
        if matches!(audio, NewAudio::Removed) {
            mine.remove_audio(self.change)?;
        }
        if let Some(source) = source {
            if old.identity() != text.identity() {
                let edit = TextEdit::between(&old, &text);
                mine.move_place(&edit, &text);
                self.edits.insert(mine.id, edit);
            }
            mine.set_source(self.change, &source, &text)?;
        }
        mine.title.clone_from(&theirs.title);
        // A newer text can come in a lower version. Going back would let an old deletion take the entry.
        mine.version = mine.version.max(theirs.version);
        (mine.text_version, mine.text_updated_at) = (theirs.text_version, theirs.text_updated_at);
        mine.updated_at = theirs.updated_at;
        let is_refused = theirs.recording_is_deleted_by(mine);
        mine.merge_deleted_recordings(theirs);
        match audio {
            // Later than theirs, so that the deletion reaches them.
            NewAudio::Removed if is_refused => mine.mark_updated(self.change.now),
            NewAudio::Removed => {}
            NewAudio::Kept(words) => {
                let timings_hash = mine.set_words(self.change, &words)?;
                if let Some(audio) = &mut mine.audio {
                    (audio.text, audio.timings_hash) = (text.identity(), timings_hash);
                }
                // Later than theirs, so that the recording reaches the other devices.
                mine.mark_updated(self.change.now);
            }
            NewAudio::Theirs { words, json, file } => {
                let is_same = audio_hash(mine) == audio_hash(theirs);
                if let Some(json) = json {
                    mine.store_words(self.change, &json)?;
                }
                if !is_same {
                    mine.discard_file(self.change);
                }
                // What the user freed was speech, which can be made again.
                mine.audio_is_freed &= !theirs.has_recording();
                mine.audio.clone_from(&theirs.audio);
                if let Some(file) = file {
                    self.settle_audio(mine, theirs, file, &words)?;
                }
                mine.keep_place(self.change, is_same)?;
            }
        }
        Ok(())
    }

    /// What the entry gets for its audio with `text`; none when it has to stay as it is.
    fn new_audio(
        &mut self,
        mine: &EntryRecord,
        theirs: &EntryRecord,
        old: &TextProjection,
        text: &TextProjection,
    ) -> Result<Option<NewAudio>> {
        match self.fate_of_recording(mine, theirs, old, text)? {
            Fate::Blocks => {
                // Nothing is on its way: the notes do not wait.
                self.waiting.remove(&mine.id);
                self.merged.blocked.insert(mine.id);
                return Ok(None);
            }
            Fate::Stays(words) => return Ok(Some(NewAudio::Kept(words))),
            Fate::GivesWay => {}
        }
        // One that was deleted here, and that they do not know of yet, does not come back with their text.
        let Some(audio) = theirs.audio.as_ref().filter(|_| !theirs.recording_is_deleted_by(mine)) else {
            return Ok(Some(NewAudio::Removed));
        };
        let own = mine.audio.as_ref().filter(|own| own.timings_hash == audio.timings_hash);
        let (words, json) = match own {
            Some(_) => (mine.stored_words(self.change)?, None),
            None => {
                let Some(json) = self.content(&audio.timings_hash) else { return Ok(None) };
                let Ok(words) = timings::decode(&json) else { return Ok(None) };
                (words, Some(json))
            }
        };
        if !fits(audio, &words, text) {
            return Ok(None);
        }
        let mut file = None;
        if mine.audio_file.is_some() && audio_hash(mine) != audio_hash(theirs) {
            file = self.take_brought_audio(mine.id, &audio.hash);
            // Nobody may ever have shared it: the rest of the record does not wait then.
            let may_come =
                self.shared.audio.contains(&audio.hash) || self.shared.found.get(&audio.hash) != Some(&Object::Missing);
            if file.is_none() && may_come {
                return Ok(None);
            }
        }
        Ok(Some(NewAudio::Theirs { words, json, file }))
    }

    /// A recording may exist in one copy, and the other device may never have known it. It gives way only when the user
    /// deleted or replaced it there. Otherwise speech, which can be made again, gives way to it; another recording does
    /// not.
    fn fate_of_recording(
        &self,
        mine: &EntryRecord,
        theirs: &EntryRecord,
        old: &TextProjection,
        text: &TextProjection,
    ) -> Result<Fate> {
        let is_same = audio_hash(theirs) == audio_hash(mine);
        if !mine.has_recording() || is_same || mine.recording_is_deleted_by(theirs) {
            return Ok(Fate::GivesWay);
        }
        if theirs.has_recording() && !theirs.recording_is_deleted_by(mine) {
            return Ok(Fate::Blocks);
        }
        let words = timings::carried(&mine.words(self.change)?, old, text);
        Ok(if words.is_empty() { Fate::Blocks } else { Fate::Stays(words) })
    }

    /// Takes the later place in the text and the later seconds, each where it means the same here.
    fn take_position(&self, mine: &mut EntryRecord, theirs: &EntryRecord) {
        let mut position = mine.position();
        let mut other = theirs.position();
        other.place.take_if(|place| place.text != *mine.text);
        position.merge(&other, audio_hash(mine));
        mine.set_position(position);
    }

    /// The file of the audio the entry has the record of. Freed audio comes back only when the user asks.
    fn find_missing_audio(&mut self, mine: &mut EntryRecord, theirs: &EntryRecord) -> Result<()> {
        let Some(hash) = audio_hash(mine).map(str::to_owned) else { return Ok(()) };
        if mine.audio_file.is_some() || mine.audio_is_freed || audio_hash(theirs) != Some(&hash) {
            return Ok(());
        }
        let words = mine.words(self.change)?;
        if words.is_empty() {
            return Ok(());
        }
        if let Some(file) = self.take_brought_audio(mine.id, &hash) {
            self.settle_audio(mine, theirs, file, &words)?;
            mine.keep_place(self.change, true)?;
        }
        Ok(())
    }

    /// The entry has the file of its audio now.
    fn settle_audio(
        &mut self,
        mine: &mut EntryRecord,
        theirs: &EntryRecord,
        file: String,
        words: &[WordTiming],
    ) -> Result<()> {
        let Some(hash) = audio_hash(mine).map(str::to_owned) else { return Ok(()) };
        mine.audio_file = Some(file);
        mine.audio_is_freed = false;
        // Seconds of the audio before have no way into this one, so that even older ones measured in it can be taken.
        mine.listened.take_if(|listened| listened.audio != hash);
        self.take_position(mine, theirs);
        let mut position = mine.position();
        position.settle(&hash, is_in_book(self.change, mine)?, words, mine.text_length);
        mine.set_position(position);
        Ok(())
    }

    /// The name of the file of the entry's audio, when it was brought. Else it is noted, or needed.
    fn take_brought_audio(&mut self, entry: Uuid, hash: &str) -> Option<String> {
        if let Some(audio) = self.brought.remove(&entry).filter(|audio| audio.hash == hash) {
            self.change.added.take(audio.file);
            return Some(audio.name);
        }
        if self.brings_later && matches!(self.shared.found.get(hash), Some(Object::Here(_))) {
            self.to_bring.push((entry, hash.into()));
        } else {
            self.merged.needs.insert(Need { is_audio: true, hash: hash.into() });
        }
        None
    }
}

fn audio_hash(entry: &EntryRecord) -> Option<&str> {
    entry.audio.as_ref().map(|audio| audio.hash.as_str())
}

/// Audio never comes without the timings of the text it is with.
fn fits(audio: &Json<crate::audio::Audio>, words: &[WordTiming], text: &TextProjection) -> bool {
    audio.text == text.identity() && timings::require_usable(words, text.length()).is_ok()
}
