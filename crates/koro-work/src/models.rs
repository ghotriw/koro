//! The models on this device. The app loads their files; here is said which, whether they are right, and when a model is whole.
//!
//! ```text
//! phonon/             the model, in place with one rename and so always whole
//!   .installed        which one it is; without it somebody put it there by hand, and it is taken as it is
//! .loading/
//!   phonon-REVISION/  files that were loaded and checked
//!   gone-phonon/      a model that is being deleted
//!   old-phonon/       one that a new one is taking the place of
//! ```

use std::fs::{self, File};
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use koro_book::hash_of_file;
use serde::{Deserialize, Serialize};

use crate::engine::{ENGINES, SpeechEngine, engine_of};
use crate::pack::{MARKER, Pack, PackFile};

#[derive(Debug, thiserror::Error)]
pub enum ModelError {
    #[error("no model {0}")]
    Unknown(String),
    /// Bytes that have to be free.
    #[error("not enough free space: {needed} bytes")]
    NoSpace { needed: u64 },
    #[error("a damaged file: {0}")]
    Damaged(String),
    /// Somebody speaks with it, or wants to.
    #[error("the model is in use")]
    InUse,
    #[error(transparent)]
    File(#[from] io::Error),
}

/// What there is of a model. Whether a download runs is known to the app.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ModelState {
    /// `loaded` of `size` bytes are here and checked.
    Missing { loaded: u64, size: u64 },
    /// `size` is what it takes on the device, once it was used. `is_old`: this version of the app has another one, which
    /// can be loaded and then takes its place.
    Installed { size: u64, is_old: bool },
}

/// A file to be loaded.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Download {
    /// Its name in the model, for `arrived`.
    pub path: String,
    pub url: String,
    pub size: u64,
}

#[derive(Serialize, Deserialize)]
struct Installed {
    version: String,
    revision: String,
    /// With what the system adds.
    size: u64,
}

pub struct Models {
    root: PathBuf,
    packs: Vec<Pack>,
    /// It has the models in memory, for whoever needs one.
    engine: Arc<SpeechEngine>,
    /// Held by every change of the folder.
    changes: Mutex<()>,
}

impl Models {
    /// Finishes what an ended app had only to put in its place, and deletes what an older version of it left half-made. A model of an older version stays until the new
    /// one is there.
    pub fn open(root: PathBuf, packs: Vec<Pack>, engine: Arc<SpeechEngine>) -> Self {
        let models = Self { root, packs, engine, changes: Mutex::default() };
        for pack in &models.packs {
            let old = models.root.join(LOADING).join(format!("{OLD}-{}", pack.id));
            if !models.is_installed(&pack.id) && old.exists() {
                // The app ended before the new one was in its place, which can fail now.
                let _ = fs::rename(old, models.folder(&pack.id));
            }
            if pack.files.iter().all(|file| models.is_loaded(pack, file)) {
                // What fails now fails again at the next `load`, which tells of it.
                let _ = models.install(pack);
            }
        }
        for folder in fs::read_dir(models.root.join(LOADING)).into_iter().flatten().flatten() {
            let is_current = models.packs.iter().any(|pack| models.loading(pack) == folder.path());
            if !is_current {
                let _ = fs::remove_dir_all(folder.path());
            }
        }
        models
    }

    pub fn packs(&self) -> &[Pack] {
        &self.packs
    }

    pub fn state(&self, id: &str) -> Result<ModelState, ModelError> {
        self.known(id)?;
        let folder = self.folder(id);
        let pack = self.pack(id);
        if folder.is_dir() {
            let installed = self.installed(id);
            let is_old =
                installed.as_ref().zip(pack.as_ref().ok()).is_some_and(|(it, pack)| it.revision != pack.revision);
            let size = installed.map_or_else(|| size_of(&folder), |installed| installed.size);
            return Ok(ModelState::Installed { size, is_old });
        }
        let pack = pack?;
        Ok(ModelState::Missing { loaded: self.loaded(pack), size: pack.size() })
    }

    pub fn is_installed(&self, id: &str) -> bool {
        self.known(id).is_ok() && self.folder(id).is_dir()
    }

    /// The version that is here, for the audio it makes.
    pub fn version(&self, id: &str) -> Option<String> {
        self.is_installed(id).then(|| match self.installed(id) {
            Some(installed) => installed.version,
            None => self.pack(id).map_or(id, |pack| &pack.version).into(),
        })
    }

    /// The version of the model that speaks this voice: the one here, else the one that can be loaded.
    pub fn version_for(&self, voice: &str) -> String {
        let id = engine_of(voice);
        let of_pack = || self.pack(id).map_or_else(|_| id.to_owned(), |pack| pack.version.clone());
        self.version(id).unwrap_or_else(of_pack)
    }

    /// Whether the voice can speak now.
    pub fn can_speak(&self, voice: &str) -> bool {
        let id = engine_of(voice);
        ENGINES.contains(&id) && self.is_installed(id)
    }

    /// The engines that have a model.
    pub fn engines(&self) -> Vec<String> {
        ENGINES.iter().filter(|name| self.is_installed(name)).map(|name| name.to_string()).collect()
    }

    pub fn engine(&self) -> &Arc<SpeechEngine> {
        &self.engine
    }

    fn folder(&self, id: &str) -> PathBuf {
        self.root.join(id)
    }

    /// Begins to load a model or goes on: the files that are still missing. None when it is here, and also when it only had
    /// to be put in its place. `free` is the space on the device.
    pub fn load(&self, id: &str, free: u64) -> Result<Vec<Download>, ModelError> {
        let _changes = self.lock();
        let pack = self.pack(id)?;
        if self.installed(id).is_some_and(|installed| installed.revision == pack.revision) {
            return Ok(vec![]);
        }
        let missing: Vec<_> = pack.files.iter().filter(|file| !self.is_loaded(pack, file)).collect();
        // The system keeps a file somewhere else until it is whole, so a fifth more.
        let needed = missing.iter().map(|file| file.size).sum::<u64>() * 6 / 5 + pack.unpacked;
        if !missing.is_empty() && free < needed {
            return Err(ModelError::NoSpace { needed });
        }
        // While it is there, files are taken.
        fs::create_dir_all(self.loading(pack))?;
        if missing.is_empty() {
            self.install(pack)?;
        }
        let download = |file: &PackFile| Download { path: file.path.clone(), url: pack.url(file), size: file.size };
        Ok(missing.into_iter().map(download).collect())
    }

    /// Takes the file that was loaded for `path`, wherever the system has put it, and with the last one the model is
    /// installed; a new version of one that is here once the engine has finished what it speaks. A file for a model that was deleted meanwhile, or that no version here knows, is only deleted.
    pub fn arrived(&self, id: &str, url: &str, file: &Path) -> Result<(), ModelError> {
        let result = self.take(id, url, file);
        let _ = fs::remove_file(file);
        result
    }

    fn take(&self, id: &str, url: &str, file: &Path) -> Result<(), ModelError> {
        let pack = self.pack(id)?;
        let Some(wanted) = pack.files.iter().find(|wanted| pack.url(wanted) == url) else { return Ok(()) };
        let folder = self.loading(pack);
        if !folder.is_dir() {
            return Ok(());
        }
        // Without the lock, since it takes a while. Nobody else has this file.
        let checked = check(file, wanted);
        let _changes = self.lock();
        // The model can have been deleted meanwhile, and then nobody wants to hear of the file.
        if !folder.is_dir() {
            return Ok(());
        }
        checked?;
        let place = folder.join(&wanted.path);
        fs::create_dir_all(place.parent().expect("it is in the folder"))?;
        if fs::rename(file, &place).is_err() {
            // On another volume. Under another name until it is whole, since a file that is there counts as checked.
            let copy = folder.join(format!(".{}", wanted.sha256));
            fs::copy(file, &copy)?;
            File::open(&copy)?.sync_all()?;
            fs::rename(&copy, &place)?;
        }
        if pack.files.iter().all(|file| self.is_loaded(pack, file)) { self.install(pack) } else { Ok(()) }
    }

    /// Deletes a model with all that was loaded of it.
    pub fn delete(&self, id: &str) -> Result<(), ModelError> {
        // Before anything else: the name becomes a path.
        self.known(id)?;
        let _changes = self.lock();
        if self.is_installed(id) {
            let gone = self.engine.free_for(|| self.take_away(id, GONE)).ok_or(ModelError::InUse)??;
            // The rest goes at the next launch.
            gone.map(fs::remove_dir_all);
        }
        match self.pack(id).map(|pack| fs::remove_dir_all(self.loading(pack))) {
            Ok(Err(error)) if error.kind() != io::ErrorKind::NotFound => Err(error.into()),
            _ => Ok(()),
        }
    }

    fn install(&self, pack: &Pack) -> Result<(), ModelError> {
        let loading = self.loading(pack);
        let size = pack.size() + pack.unpacked;
        let installed = Installed { version: pack.version.clone(), revision: pack.revision.clone(), size };
        fs::write(loading.join(MARKER), serde_json::to_vec(&installed).expect("it is plain"))?;
        // If the app ends here or between the two, all files are loaded, and the next launch installs them.
        if !self.is_installed(&pack.id) {
            // Nobody reads its files yet, so nobody is waited for: a chapter takes minutes.
            return Ok(fs::rename(loading, self.folder(&pack.id))?);
        }
        self.engine.wait_free_for(|| {
            let old = self.take_away(&pack.id, OLD)?;
            let renamed = fs::rename(loading, self.folder(&pack.id));
            if let Some(old) = old {
                if renamed.is_ok() {
                    // The rest goes at the next launch.
                    let _ = fs::remove_dir_all(old);
                } else {
                    fs::rename(old, self.folder(&pack.id))?;
                }
            }
            renamed
        })?;
        Ok(())
    }

    /// Moves a model to where the next launch deletes it, with one rename, so that never half a model is there. None if there is none.
    fn take_away(&self, id: &str, to: &str) -> io::Result<Option<PathBuf>> {
        if !self.is_installed(id) {
            return Ok(None);
        }
        let gone = self.root.join(LOADING).join(format!("{to}-{id}"));
        fs::create_dir_all(self.root.join(LOADING))?;
        if gone.exists() {
            fs::remove_dir_all(&gone)?;
        }
        fs::rename(self.folder(id), &gone)?;
        Ok(Some(gone))
    }

    fn installed(&self, id: &str) -> Option<Installed> {
        serde_json::from_slice(&fs::read(self.folder(id).join(MARKER)).ok()?).ok()
    }

    /// A model of a manifest, or an engine that can have one put there by hand.
    fn known(&self, id: &str) -> Result<(), ModelError> {
        let is_known = ENGINES.contains(&id) || self.pack(id).is_ok();
        if is_known { Ok(()) } else { Err(ModelError::Unknown(id.into())) }
    }

    fn pack(&self, id: &str) -> Result<&Pack, ModelError> {
        self.packs.iter().find(|pack| pack.id == id).ok_or_else(|| ModelError::Unknown(id.into()))
    }

    fn loading(&self, pack: &Pack) -> PathBuf {
        self.root.join(LOADING).join(format!("{}-{}", pack.id, pack.revision))
    }

    fn is_loaded(&self, pack: &Pack, file: &PackFile) -> bool {
        fs::metadata(self.loading(pack).join(&file.path)).is_ok_and(|found| found.len() == file.size)
    }

    fn loaded(&self, pack: &Pack) -> u64 {
        pack.files.iter().filter(|file| self.is_loaded(pack, file)).map(|file| file.size).sum()
    }

    fn lock(&self) -> MutexGuard<'_, ()> {
        self.changes.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

const LOADING: &str = ".loading";
/// A model that is being deleted.
const GONE: &str = "gone";
/// One that a new one is taking the place of.
const OLD: &str = "old";

/// Whether the file is the one that was published. Then it is on the disk for good.
fn check(file: &Path, wanted: &PackFile) -> Result<(), ModelError> {
    let mut content = File::open(file)?;
    if content.metadata()?.len() != wanted.size || hash_of_file(&mut content)? != wanted.sha256 {
        return Err(ModelError::Damaged(wanted.path.clone()));
    }
    Ok(content.sync_all()?)
}

fn size_of(folder: &Path) -> u64 {
    let size = |item: fs::DirEntry| match item.metadata() {
        Ok(data) if data.is_dir() => size_of(&item.path()),
        Ok(data) => data.len(),
        Err(_) => 0,
    };
    fs::read_dir(folder).into_iter().flatten().flatten().map(size).sum()
}
