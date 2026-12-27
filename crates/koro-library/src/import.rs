//! Imports an EPUB as a folder with a chapter in each entry.
//!
//! The files are written to the book's own folder first, and then the store names the book. An app that ends in between
//! leaves a folder nobody names, which the next launch removes.

use std::collections::HashMap;
use std::fs::{self, File};
use std::ops::ControlFlow;
use std::path::{Path, PathBuf};

use koro_book::{ChapterId, ImportError, ImportOptions, ImportReport, import_epub, sha256_hex};
use uuid::Uuid;

use crate::change::checkpoint;
use crate::commands::next_folder_position;
use crate::error::Result;
use crate::files::{Unfinished, sync};
use crate::library::Library;
use crate::records::*;
use crate::store::{Json, Record};
use crate::time::{Dated, Time};

const SOURCE: &str = "source.epub";

#[derive(Debug, Clone)]
pub struct ImportRequest {
    pub file: PathBuf,
    /// The name the user knows the file by. It names a book without a title.
    pub file_name: Option<String>,
    /// Where the book goes. At the top when that folder was deleted meanwhile.
    pub parent: Option<Uuid>,
    /// What the book is spoken with: the user's last choice.
    pub speech: Option<Speech>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ImportStep {
    Copying,
    Reading,
    SavingImages,
    Saving,
}

/// Called on the thread of the import. No lock is held.
pub trait ImportObserver {
    /// `share` is that of the whole import, 0 to 1. Says whether to go on.
    fn progress(&self, step: ImportStep, share: f64) -> bool;
    /// The cover of the library for this image of the book, a square JPEG; none when the system cannot read it.
    fn cover(&self, image: &Path) -> Option<Vec<u8>>;
}

#[derive(Debug)]
pub struct ImportOutcome {
    pub folder: Uuid,
    pub title: String,
    pub chapter_count: usize,
    pub report: ImportReport,
}

struct Chapter {
    record: EntryRecord,
    source: Vec<u8>,
}

impl Library {
    pub fn import_book(&self, request: ImportRequest, observer: &dyn ImportObserver) -> Result<ImportOutcome> {
        let progress = |step, share| {
            if observer.progress(step, share) { Ok(()) } else { Err(ImportError::Cancelled) }
        };
        // Before the work, not after it.
        let speech = request.speech.map(Speech::normalized).transpose()?;
        let (id, now) = (Uuid::new_v4(), Time::now());
        let directory = self.files.book(id);
        let mut unfinished = Unfinished::default();
        unfinished.add(directory.clone());

        progress(ImportStep::Copying, 0.0)?;
        fs::create_dir_all(&directory)?;
        let source = directory.join(SOURCE);
        // Byte by byte: a copy with the permissions of the original could be read-only.
        std::io::copy(&mut File::open(&request.file)?, &mut File::create(&source)?)?;
        // Read from the copy the book keeps, so what is said of the source is true of it.
        let name = request.file_name.or_else(|| Some(request.file.file_name()?.to_string_lossy().into()));
        let options = ImportOptions { file_name: name, ..Default::default() };
        let imported = import_epub(&source, options, &mut |share| match observer
            .progress(ImportStep::Reading, 0.05 + share * 0.45)
        {
            true => ControlFlow::Continue(()),
            false => ControlFlow::Break(()),
        })?;
        let (mut book, report, mut archive) = (imported.book, imported.report, imported.archive);

        for (index, resource) in book.resources.iter().enumerate() {
            progress(ImportStep::SavingImages, 0.5 + 0.4 * index as f64 / book.resources.len() as f64)?;
            sync(&archive.write(resource, &directory)?)?;
        }
        sync(&source)?;
        sync(&directory)?;
        checkpoint("book files written");

        progress(ImportStep::Saving, 0.9)?;
        let cover = book.cover.as_ref().and_then(|cover| book.resources.iter().find(|resource| resource.id == *cover));
        let cover = cover.and_then(|cover| observer.cover(&directory.join(&cover.hash)));

        let ids: HashMap<ChapterId, Uuid> = book.chapters.iter().map(|c| (c.id.clone(), Uuid::new_v4())).collect();
        let names = ids.iter().map(|(temporary, id)| (temporary.clone(), id.to_string())).collect();
        let data = BookData {
            contents: contents(&book.contents, &ids, 1),
            importer_version: book.source.importer_version,
            resources: book
                .resources
                .iter()
                .map(|r| ResourceRef { hash: r.hash.clone(), id: r.id.clone(), media_type: r.media_type.clone() })
                .collect(),
            source_format: book.source.format.clone(),
            source_hash: book.source.file_hash.clone(),
            source_refs: std::mem::take(&mut book.source_references)
                .into_iter()
                .filter_map(|r| {
                    let entry = *ids.get(&r.chapter)?;
                    Some(SourceRef { anchor: r.anchor, entry, fragment: r.fragment, note: r.note, path: r.path })
                })
                .collect(),
        };
        let mut chapters = vec![];
        for (index, mut chapter) in std::mem::take(&mut book.chapters).into_iter().enumerate() {
            chapter.document.replace_chapter_ids(&names);
            let source = chapter.document.to_json();
            let text = chapter.document.projection();
            let title = chapter.title.unwrap_or_else(|| format!("Chapter {}", index + 1));
            let mut record = EntryRecord::new(ids[&chapter.id], id, title, ContentKind::Document, index as i64, now);
            record.is_primary = chapter.is_primary;
            record.source_hash = sha256_hex(&source);
            record.text = Json(text.identity());
            record.text_length = text.length();
            chapters.push(Chapter { record, source });
        }
        progress(ImportStep::Saving, 0.95)?;

        let title = book.metadata.title.clone();
        let chapter_count = chapters.len();
        self.change(|change| {
            // From here on they are the change's, which keeps them as soon as it is stored.
            change.added.take(unfinished);
            let position = next_folder_position(change)?;
            let mut folder = FolderRecord::new(id, title.clone(), "book.fill".into(), FolderKind::Book, position, now);
            let parent = request.parent.map(|parent| FolderRecord::find(change, parent)).transpose()?.flatten();
            folder.parent_id = parent.filter(|parent| parent.kind != FolderKind::Book).map(|parent| parent.id);
            folder.credits = Json(
                book.metadata.credits.iter().map(|c| Credit { name: c.name.clone(), role: c.role.clone() }).collect(),
            );
            folder.language = book.metadata.language.clone();
            folder.speech = speech.map(|speech| Json(Dated { value: speech, at: Some(now) }));
            folder.book_data_hash = Some(data.hash()?);
            if let Some(cover) = cover {
                let (file, hash) = change.add_cover(&cover)?;
                folder.cover_file = Some(file);
                folder.cover_hash = Some(hash);
            }
            change.save_folder(&folder)?;
            BookRecord { folder_id: id, data: Json(data), source_file: Some(SOURCE.into()) }.save(change)?;
            for Chapter { record, source } in &chapters {
                record.save(change)?;
                change
                    .prepare_cached("INSERT INTO texts (entry_id, source) VALUES (?, ?)")?
                    .execute((record.id, source))?;
                change.changes.entries.insert(record.id);
            }
            Ok(())
        })?;
        Ok(ImportOutcome { folder: id, title, chapter_count, report })
    }
}

/// Deeper than any real contents, and well within what the reader of the store and a screen can take.
const MAX_CONTENTS_DEPTH: usize = 32;

/// The contents with the entries' IDs. An item whose chapter is unknown keeps its label. Below the greatest depth what is
/// inside an item follows it, so nothing is lost.
fn contents(items: &[koro_book::ContentsItem], ids: &HashMap<ChapterId, Uuid>, depth: usize) -> Vec<ContentsItem> {
    let mut found = vec![];
    for item in items {
        let target = item.target.as_ref().and_then(|target| Some((*ids.get(&target.chapter)?, target.anchor.clone())));
        let (entry, anchor) = target.map_or((None, None), |(entry, anchor)| (Some(entry), anchor));
        let is_deepest = depth == MAX_CONTENTS_DEPTH;
        let inside = contents(&item.children, ids, if is_deepest { depth } else { depth + 1 });
        let (children, following) = if is_deepest { (vec![], inside) } else { (inside, vec![]) };
        found.push(ContentsItem { anchor, children, entry, label: item.label.clone() });
        found.extend(following);
    }
    found
}
