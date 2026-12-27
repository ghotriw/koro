//! A book that is not here. It is taken whole or not at all: its data, its images and the text of every chapter.

use std::collections::HashSet;
use std::fs;

use koro_book::TextProjection;
use uuid::Uuid;

use super::{Merge, Need};
use crate::audio::project;
use crate::error::Result;
use crate::files::sync;
use crate::records::*;
use crate::store::{Json, Record};
use crate::time::Time;

impl Merge<'_, '_> {
    /// Stores the book with its chapters. False, with nothing stored, when something of it is missing or does not fit.
    pub(super) fn add_book(&mut self, book: &FolderRecord, chapters: &[&EntryRecord]) -> Result<bool> {
        let Some(hash) = &book.book_data_hash else { return Ok(false) };
        let data = self.content(hash);
        let data = data.as_deref().and_then(|data| serde_json::from_slice::<BookData>(data).ok());
        // Everything is asked for at once, not one after another.
        let texts: Vec<_> = chapters.iter().map(|chapter| self.content(&chapter.source_hash)).collect();
        let Some(data) = data else { return Ok(false) };
        let images: Vec<_> =
            data.resources.iter().map(|image| Some((&image.hash, self.content(&image.hash)?))).collect();
        let (Some(texts), Some(images)) = (all(texts), all(images)) else { return Ok(false) };

        let ids: HashSet<_> = chapters.iter().map(|chapter| chapter.id).collect();
        let is_whole = data.hash()? == *hash
            && names_only(&data.contents, &ids)
            && data.source_refs.iter().all(|reference| ids.contains(&reference.entry));
        let texts: Option<Vec<(Vec<u8>, TextProjection)>> = chapters
            .iter()
            .zip(texts)
            .map(|(chapter, source)| {
                let text = project(chapter.kind, &source).ok()?;
                (chapter.kind == ContentKind::Document).then_some((source, text))
            })
            .collect();
        let Some(texts) = texts.filter(|_| is_whole) else { return Ok(false) };

        // The images are kept in memory until all of them are here: they are those of one book.
        let directory = self.change.files.book(book.id);
        self.change.added.add(directory.clone());
        let write = || -> std::io::Result<()> {
            fs::create_dir_all(&directory)?;
            for (name, image) in images {
                let path = directory.join(name);
                fs::write(&path, image)?;
                sync(&path)?;
            }
            sync(&directory)
        };
        if write().is_err() {
            // As on a full disk. The rest of the merge goes on.
            let _ = fs::remove_dir_all(&directory);
            self.merged.needs.insert(Need { is_audio: false, hash: hash.clone() });
            return Ok(false);
        }

        book.save(self.change)?;
        BookRecord { folder_id: book.id, data: Json(data), source_file: None }.save(self.change)?;
        for (chapter, (source, text)) in chapters.iter().zip(texts) {
            let words = chapter.audio.as_ref().and_then(|audio| self.content(&audio.timings_hash));
            let has_all = chapter.audio.is_none() || words.is_some();
            if has_all && self.store_entry(chapter, &source, &text, words.as_deref())? {
                continue;
            }
            // Its text comes with the book all the same. Below their version, so that the next merge asks again.
            let mut waiting = (*chapter).clone();
            (waiting.audio, waiting.listened) = (None, None);
            (waiting.version, waiting.updated_at) = (0, Time::default());
            self.store_entry(&waiting, &source, &text, None)?;
        }
        Ok(true)
    }
}

fn all<T>(found: Vec<Option<T>>) -> Option<Vec<T>> {
    found.into_iter().collect()
}

fn names_only(contents: &[ContentsItem], chapters: &HashSet<Uuid>) -> bool {
    contents
        .iter()
        .all(|item| item.entry.is_none_or(|entry| chapters.contains(&entry)) && names_only(&item.children, chapters))
}
