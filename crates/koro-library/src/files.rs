//! The files of the library. They are in a folder named by the store's ID, so a store made anew, after the old one was
//! lost, never takes the old one's audio for files that nothing names.

use std::collections::HashSet;
use std::fs::{self, File};
use std::io;
use std::path::{Path, PathBuf};

use rusqlite::Connection;
use uuid::Uuid;

use crate::error::Result;

const FOLDER: &str = "Files";

#[derive(Debug, Clone)]
pub struct Files {
    /// The entries' audio.
    pub audio: PathBuf,
    pub covers: PathBuf,
    /// A folder for each book, named by its ID, with its images and its source.
    pub books: PathBuf,
    /// The recordings the user chose, until they are aligned.
    pub chosen: PathBuf,
    /// What is being made. The store never names anything here.
    pub making: PathBuf,
}

impl Files {
    pub fn open(root: &Path, store: &Connection) -> Result<Self> {
        let id: Uuid = store.query_row("SELECT id FROM library", [], |row| row.get(0))?;
        let own = root.join(FOLDER).join(id.to_string());
        let folder = |name| own.join(name);
        let (audio, covers, books) = (folder("Audio"), folder("Covers"), folder("Books"));
        let (chosen, making) = (folder("Chosen"), folder("Making"));
        let files = Self { audio, covers, books, chosen, making };
        for folder in [&files.audio, &files.covers, &files.books, &files.chosen, &files.making] {
            fs::create_dir_all(folder)?;
        }
        Ok(files)
    }

    pub fn book(&self, id: Uuid) -> PathBuf {
        self.books.join(id.to_string())
    }

    /// Removes the files the store does not name: those of a change that the app did not live to finish. Only for a store
    /// that was just opened, before any change.
    pub fn remove_unnamed(&self, store: &Connection) -> Result<()> {
        // All names first: a store that cannot be read ends this with every file in place.
        let named = |sql: &str| -> rusqlite::Result<HashSet<String>> {
            store.prepare(sql)?.query_map([], |r| r.get(0))?.collect()
        };
        let audio = named("SELECT audio_file FROM entries WHERE audio_file IS NOT NULL")?;
        let covers = named("SELECT cover_file FROM folders WHERE cover_file IS NOT NULL")?;
        let chosen = named("SELECT file FROM chosen_files")?;
        let books: Vec<Uuid> =
            store.prepare("SELECT folder_id FROM books")?.query_map([], |row| row.get(0))?.collect::<Result<_, _>>()?;
        let books = books.iter().map(Uuid::to_string).collect();
        let nothing = HashSet::new();
        let kinds = [
            (&self.audio, audio),
            (&self.covers, covers),
            (&self.books, books),
            (&self.chosen, chosen),
            (&self.making, nothing),
        ];
        for (folder, names) in kinds {
            for item in fs::read_dir(folder)? {
                let item = item?;
                if !item.file_name().to_str().is_some_and(|name| names.contains(name)) {
                    remove(&item.path());
                }
            }
        }
        Ok(())
    }
}

/// Deletes the store and the files of every library in `root`, and nothing else there.
pub fn remove_all(root: &Path) -> Result<()> {
    let ignoring_missing = |result: io::Result<()>| match result {
        Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
        _ => Ok(()),
    };
    for path in crate::store::paths(root) {
        ignoring_missing(fs::remove_file(path))?;
    }
    ignoring_missing(fs::remove_dir_all(root.join(FOLDER)))?;
    Ok(())
}

/// A file or a folder. One that cannot be removed now is removed when the library is opened next.
fn remove(path: &Path) {
    let _ = if path.is_dir() { fs::remove_dir_all(path) } else { fs::remove_file(path) };
}

/// Files that are made for a change. They are removed unless the change is stored.
#[derive(Default)]
pub struct Unfinished(Vec<PathBuf>);

impl Unfinished {
    pub fn add(&mut self, path: PathBuf) {
        self.0.push(path);
    }

    /// Takes over the files of another guard.
    pub fn take(&mut self, mut other: Self) {
        self.0.append(&mut other.0);
    }

    pub fn keep(mut self) {
        self.0.clear();
    }
}

impl Drop for Unfinished {
    fn drop(&mut self) {
        self.0.iter().for_each(|path| remove(path));
    }
}

/// Files that a change replaces or deletes. They go once it is stored.
#[derive(Default)]
pub struct Replaced(Vec<PathBuf>);

impl Replaced {
    pub fn add(&mut self, path: PathBuf) {
        self.0.push(path);
    }

    pub fn remove(self) {
        self.0.iter().for_each(|path| remove(path));
    }
}

/// Puts the file on the disk for good, before the store names it.
pub fn sync(path: &Path) -> io::Result<()> {
    File::open(path)?.sync_all()
}
