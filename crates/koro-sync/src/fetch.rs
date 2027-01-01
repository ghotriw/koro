//! Copies files of the folder to this device and checks them against their hashes.

use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::path::PathBuf;
use std::time::{Duration, Instant};

use koro_library::{Library, Object, Objects, Uuid};

use crate::Result;
use crate::folder::{Copied, SharedFolder};
use crate::layout::{OBJECTS, object, parse_object};
use crate::sync::{Step, SyncObserver, tell};

/// So long a wait lasts before the folder is asked again, whatever it says.
const LOOK: Duration = Duration::from_secs(2);

/// Has no file in the folder: everybody has it.
pub fn is_empty(hash: &str) -> bool {
    hash == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
}

/// A file of the folder that is wanted here.
#[derive(Debug, Clone)]
pub struct Wanted {
    pub name: String,
    pub hash: String,
}

pub struct Fetch<'a> {
    folder: &'a dyn SharedFolder,
    observer: &'a dyn SyncObserver,
    /// How long to wait when nothing comes any more. What is on its way goes on, and the next sync takes it.
    patience: Duration,
    /// Files that are whole and checked, until the library has taken them.
    directory: PathBuf,
    here: HashMap<String, PathBuf>,
    /// What the folder lists.
    listed: HashSet<String>,
    pub damaged: HashSet<String>,
}

impl<'a> Fetch<'a> {
    pub fn new(
        library: &Library,
        folder: &'a dyn SharedFolder,
        observer: &'a dyn SyncObserver,
        patience: Duration,
    ) -> Result<Self> {
        // In the library's own place for what is being made: on the same disk, and emptied when the app was killed.
        let directory = library.place_to_make(&format!("sync-{}", Uuid::new_v4()));
        fs::create_dir(&directory)?;
        let (here, damaged) = Default::default();
        Ok(Self { folder, observer, patience, directory, here, listed: objects(folder)?, damaged })
    }

    /// A path for a file that is only needed during the sync.
    pub fn place(&self) -> PathBuf {
        self.directory.join(Uuid::new_v4().to_string())
    }

    pub fn path(&self, hash: &str) -> Option<&PathBuf> {
        self.here.get(hash)
    }

    /// Brings objects that are not here yet, and returns how many came. Each is asked for once in a sync.
    pub fn bring_objects(&mut self, hashes: impl IntoIterator<Item = String>, is_audio: bool) -> Result<usize> {
        let is_wanted = |hash: &String| !self.here.contains_key(hash) && !self.damaged.contains(hash);
        let wanted: Vec<_> = hashes
            .into_iter()
            .filter(|hash| is_wanted(hash) && (is_empty(hash) || self.listed.contains(hash)))
            .filter_map(|hash| Some(Wanted { name: object(&hash)?, hash }))
            .collect();
        self.bring(wanted, is_audio)
    }

    /// Asks for all of them at once and takes them as they come, so that one which does not come holds up no other. In a hurry only what is
    /// here already is taken, and no audio, which can be a lot.
    pub fn bring(&mut self, mut wanted: Vec<Wanted>, is_audio: bool) -> Result<usize> {
        let total = wanted.len();
        let mut came = 0;
        let mut last = Instant::now();
        loop {
            let mut coming = vec![];
            let mut hurries = false;
            for file in wanted {
                hurries = tell(self.observer, Step::Fetching { done: came, total })?;
                if hurries && is_audio {
                    return Ok(came);
                }
                match self.take(&file)? {
                    Copied::Here => (came, last) = (came + 1, Instant::now()),
                    Copied::Coming => coming.push(file),
                    Copied::Missing => {}
                }
            }
            let waited = last.elapsed();
            // Not for good: the user can be back before the next file.
            if coming.is_empty() || hurries {
                return Ok(came);
            }
            if waited >= self.patience {
                // Nothing comes now, so whatever else is asked for is not waited for either.
                self.patience = Duration::ZERO;
                return Ok(came);
            }
            self.folder.wait(LOOK.min(self.patience - waited));
            wanted = coming;
        }
    }

    fn take(&mut self, file: &Wanted) -> Result<Copied> {
        let path = self.place();
        if is_empty(&file.hash) {
            File::create(&path)?;
        } else {
            let copied = self.folder.copy(&file.name, &path)?;
            if copied != Copied::Here {
                return Ok(copied);
            }
            if koro_book::hash_of_file(&mut File::open(&path)?)? != file.hash {
                fs::remove_file(&path)?;
                self.damaged.insert(file.hash.clone());
                return Ok(Copied::Missing);
            }
        }
        self.here.insert(file.hash.clone(), path);
        Ok(Copied::Here)
    }

    /// Removes copies the library has taken.
    pub fn drop_objects(&mut self, hashes: &[String]) {
        for path in hashes.iter().filter_map(|hash| self.here.remove(hash)) {
            let _ = fs::remove_file(path);
        }
    }
}

/// The hashes of the objects in the folder.
pub fn objects(folder: &dyn SharedFolder) -> Result<HashSet<String>> {
    Ok(folder.list(OBJECTS)?.iter().filter_map(|file| parse_object(&file.name)).map(str::to_owned).collect())
}

impl Objects for Fetch<'_> {
    fn find(&self, hash: &str) -> Object {
        match self.here.get(hash) {
            Some(path) => Object::Here(path.clone()),
            None if self.listed.contains(hash) => Object::Coming,
            None => Object::Missing,
        }
    }
}

impl Drop for Fetch<'_> {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.directory);
    }
}
