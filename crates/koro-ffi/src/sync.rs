//! Sharing the library between devices, for the apps: docs/phase-5.md says how. The app gives the folder.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use koro_library::{Time, Uuid};
use koro_sync::{
    Copied, DeviceState, End as SyncEnd, Event as SyncEvent, FolderError, FolderState, Kept as DeviceKept,
    Pace as SyncPace, Schedule, SeenDevice, SharedFile, Space as SharedSpace, Step, Wish as SyncWish,
};

use crate::library::KoroLibrary;

/// Why the folder could not do something.
#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum FolderProblem {
    /// It is gone, or the system no longer lets the app into it.
    #[error("the shared folder can no longer be opened")]
    AccessLost,
    #[error("the shared folder has no more room")]
    Full,
    #[error("{reason}")]
    Failed { reason: String },
}

impl From<uniffi::UnexpectedUniFFICallbackError> for FolderProblem {
    fn from(error: uniffi::UnexpectedUniFFICallbackError) -> Self {
        Self::Failed { reason: error.reason }
    }
}

impl From<FolderProblem> for FolderError {
    fn from(problem: FolderProblem) -> Self {
        match problem {
            FolderProblem::AccessLost => Self::AccessLost,
            FolderProblem::Full => Self::Full,
            FolderProblem::Failed { reason } => Self::Failed { reason },
        }
    }
}

#[uniffi::remote(Record)]
pub struct SharedFile {
    pub name: String,
    pub size: u64,
}

#[uniffi::remote(Enum)]
pub enum Copied {
    Here,
    Coming,
    Missing,
}

/// The folder the devices share. Called on the thread of the sync. Files have names such as `objects/ab/ab…`, always with `/`.
#[uniffi::export(with_foreign)]
pub trait SyncFolder: Send + Sync {
    /// Every file whose name begins with `prefix`, also those whose contents are not on this device yet. Without hidden ones. A folder
    /// with nothing in it is listed as `devices/`: what belongs there can still be on its way.
    fn list(&self, prefix: String) -> std::result::Result<Vec<SharedFile>, FolderProblem>;
    /// Copies the file to `destination`, where nothing is. One that is not here yet is asked for, and the call does not wait for it.
    fn copy(&self, name: String, destination: PathBuf) -> std::result::Result<Copied, FolderProblem>;
    /// Copies the file into the folder. Others see it whole or not at all. One of that name that is there already stays.
    fn put(&self, file: PathBuf, name: String) -> std::result::Result<(), FolderProblem>;
    /// One that is not there is deleted.
    fn delete(&self, name: String) -> std::result::Result<(), FolderProblem>;
    /// Returns when something that was asked for may have come, and after so many seconds at the latest.
    fn wait(&self, seconds: f64);
}

struct Folder(Arc<dyn SyncFolder>);

impl koro_sync::SharedFolder for Folder {
    fn list(&self, prefix: &str) -> std::result::Result<Vec<SharedFile>, FolderError> {
        Ok(self.0.list(prefix.into())?)
    }
    fn copy(&self, name: &str, destination: &Path) -> std::result::Result<Copied, FolderError> {
        Ok(self.0.copy(name.into(), destination.into())?)
    }
    fn put(&self, file: &Path, name: &str) -> std::result::Result<(), FolderError> {
        Ok(self.0.put(file.into(), name.into())?)
    }
    fn delete(&self, name: &str) -> std::result::Result<(), FolderError> {
        Ok(self.0.delete(name.into())?)
    }
    fn wait(&self, longest: Duration) {
        self.0.wait(longest.as_secs_f64());
    }
}

/// What a folder the user chose holds.
#[uniffi::remote(Enum)]
pub enum FolderState {
    Empty,
    Library(Uuid),
    /// Files of a library whose own file has not come yet.
    Arriving,
    SeveralLibraries,
    OtherFiles,
}

/// Why a sync ended early. Nothing was published then, and what had been merged stays.
#[derive(Debug, thiserror::Error, uniffi::Error)]
#[uniffi::export(Display)]
pub enum SyncError {
    #[error("the shared folder can no longer be opened")]
    AccessLost,
    #[error("the shared folder has no more room")]
    FolderFull,
    #[error("no space is left on this device")]
    OutOfSpace,
    #[error("the folder holds another library")]
    OtherLibrary,
    #[error("the folder holds no library that can be used")]
    NoLibrary { state: FolderState },
    #[error("cancelled")]
    Cancelled,
    /// Another sync of this library is still running.
    #[error("busy")]
    Busy,
    #[error("{reason}")]
    Failed { reason: String },
}

impl From<koro_sync::Error> for SyncError {
    fn from(error: koro_sync::Error) -> Self {
        use koro_sync::Error;
        match error {
            Error::Folder(FolderError::AccessLost) => Self::AccessLost,
            Error::Folder(FolderError::Full) => Self::FolderFull,
            Error::Folder(FolderError::Failed { reason }) => Self::Failed { reason },
            Error::Library(error) if error.is_out_of_space() => Self::OutOfSpace,
            Error::OtherLibrary { .. } => Self::OtherLibrary,
            Error::NoLibrary(state) => Self::NoLibrary { state },
            Error::Cancelled => Self::Cancelled,
            other => Self::Failed { reason: other.to_string() },
        }
    }
}

type Result<T> = std::result::Result<T, SyncError>;

#[derive(uniffi::Record)]
pub struct SyncOptions {
    /// The library this device shares.
    pub library: Uuid,
    /// What the other devices call this one.
    pub device_name: String,
    pub syncs_audio: bool,
    pub wish: Option<SyncWish>,
}

/// So long a sync waits for downloads when nothing comes any more.
const PATIENCE: Duration = Duration::from_secs(60);

/// What the user asked for beside the sync, once they agreed: both delete something for good.
#[uniffi::remote(Enum)]
pub enum SyncWish {
    /// All files in the folder that an earlier sync found unneeded.
    CleanUp,
    /// A device that is used no more. `anyway`: also when something of it is not here.
    Forget { device: Uuid, anyway: bool },
}

/// What a sync is doing, with counts of files.
#[derive(uniffi::Enum)]
pub enum SyncStep {
    Fetching { done: u32, total: u32 },
    Merging,
    Publishing { done: u32, total: u32 },
    Cleaning,
}

#[uniffi::remote(Enum)]
pub enum SyncPace {
    Go,
    /// There is little time, as when the app is left: what is here is published, and downloads are left for later.
    Hurry,
    Stop,
}

#[uniffi::export(with_foreign)]
pub trait SyncListener: Send + Sync {
    /// Says how to go on. Asked all the time.
    fn step(&self, step: SyncStep) -> SyncPace;
}

struct Listener(Arc<dyn SyncListener>);

impl koro_sync::SyncObserver for Listener {
    fn step(&self, step: Step) -> SyncPace {
        self.0.step(match step {
            Step::Fetching { done, total } => SyncStep::Fetching { done: done as u32, total: total as u32 },
            Step::Merging => SyncStep::Merging,
            Step::Publishing { done, total } => SyncStep::Publishing { done: done as u32, total: total as u32 },
            Step::Cleaning => SyncStep::Cleaning,
        })
    }
}

#[uniffi::remote(Enum)]
pub enum DeviceState {
    Merged,
    Damaged,
    /// Koro has to be updated here, or there when it is not newer.
    OtherFormat {
        is_newer: bool,
    },
    Coming,
}

/// Another device that shares the library.
#[uniffi::remote(Record)]
pub struct SeenDevice {
    pub id: Uuid,
    pub name: Option<String>,
    pub published_at: Option<Time>,
    pub state: DeviceState,
}

#[derive(uniffi::Record)]
pub struct SyncOutcome {
    pub devices: Vec<SeenDevice>,
    /// Files that have not come.
    pub missing: u32,
    /// Another sync can bring nothing more, unless somebody publishes.
    pub is_complete: bool,
    /// The titles of texts that keep their recording against another device.
    pub blocked: Vec<String>,
    /// The names of folders, books and texts that were not shared, since something of them is damaged here. Without the chapters of such a
    /// book.
    pub left_out: Vec<String>,
    /// None when a device said something that could not be read, or there was no time. Nothing was cleaned up then.
    pub space: Option<SharedSpace>,
    /// Why the device is still there that was to be forgotten.
    pub kept: Option<DeviceKept>,
}

/// Bytes in the folder, without what the devices say.
#[uniffi::remote(Record)]
pub struct SharedSpace {
    pub total: u64,
    /// Of files that no device needs. They are deleted a week after they were seen like that.
    pub unneeded: u64,
}

#[uniffi::remote(Enum)]
pub enum DeviceKept {
    /// It shared something that is not here: a file that has not come, or a recording of its own.
    HasMore,
    /// Its latest changes are not here.
    Arriving,
    /// What it said is damaged or of another version of Koro.
    Unusable,
}

/// Shares one library.
#[derive(uniffi::Object)]
pub struct KoroSync {
    library: Arc<KoroLibrary>,
    /// No lock: the app is called back during a sync.
    is_busy: AtomicBool,
    /// What the others had published when the last sync began. None before the first.
    seen: Mutex<Option<HashSet<String>>>,
}

struct Turn<'a>(&'a AtomicBool);

impl Drop for Turn<'_> {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}

/// How the user knows a text, a folder or a book. None when it was deleted meanwhile. One that cannot be read now is
/// named all the same: what is told of it must not be lost.
fn name(library: &koro_library::Library, id: Uuid) -> Option<String> {
    use koro_library::Error;
    let found = match library.entry(id) {
        Err(Error::EntryDeleted) => library.folder(id).map(|folder| folder.name),
        entry => entry.map(|entry| entry.title),
    };
    match found {
        Err(Error::FolderDeleted) => None,
        found => Some(found.unwrap_or_else(|error| error.to_string())),
    }
}

#[uniffi::export]
impl KoroSync {
    #[uniffi::constructor]
    pub fn new(library: Arc<KoroLibrary>) -> Self {
        Self { library, is_busy: AtomicBool::new(false), seen: Mutex::default() }
    }

    /// Changes nothing.
    pub fn look(&self, folder: Arc<dyn SyncFolder>) -> Result<FolderState> {
        Ok(koro_sync::look(&Folder(folder))?)
    }

    /// Makes an empty folder the place of a library, and returns the library's ID. Only when the user says so.
    pub fn create_library(&self, folder: Arc<dyn SyncFolder>) -> Result<Uuid> {
        Ok(koro_sync::create_library(&self.library.0, &Folder(folder))?)
    }

    /// Takes what the other devices published, then publishes this one's library. One at a time: another meanwhile is `Busy`.
    pub fn sync(
        &self,
        folder: Arc<dyn SyncFolder>,
        options: SyncOptions,
        listener: Arc<dyn SyncListener>,
    ) -> Result<SyncOutcome> {
        if self.is_busy.swap(true, Ordering::Acquire) {
            return Err(SyncError::Busy);
        }
        let _turn = Turn(&self.is_busy);
        let SyncOptions { library, device_name, syncs_audio, wish } = options;
        let options = koro_sync::Options { library, device_name, syncs_audio, patience: PATIENCE, wish };
        let (library, folder) = (&self.library.0, Folder(folder));
        // Before it, and also when it fails: the next one has its time then, and only what comes from now on is a reason.
        let seen = koro_sync::others(library, &folder)?;
        *self.seen.lock().unwrap_or_else(PoisonError::into_inner) = Some(seen);
        let outcome = koro_sync::sync(library, &folder, &options, &Listener(listener))?;
        // Its book says it.
        let chapter = |id: &Uuid| library.entry(*id).is_ok_and(|entry| outcome.left_out.contains(&entry.folder));
        let name = |id: &Uuid| name(library, *id);
        Ok(SyncOutcome {
            missing: outcome.missing.len() as u32,
            is_complete: outcome.is_complete(),
            blocked: outcome.blocked.iter().filter_map(name).collect(),
            left_out: outcome.left_out.iter().filter(|id| !chapter(id)).filter_map(name).collect(),
            devices: outcome.devices,
            space: outcome.space,
            kept: outcome.kept,
        })
    }

    /// Whether another device published since the last sync began. False before the first: that one is due anyway.
    pub fn has_news(&self, folder: Arc<dyn SyncFolder>) -> Result<bool> {
        let Some(seen) = self.seen.lock().unwrap_or_else(PoisonError::into_inner).clone() else { return Ok(false) };
        Ok(!koro_sync::others(&self.library.0, &Folder(folder))?.is_subset(&seen))
    }
}

#[uniffi::remote(Enum)]
pub enum SyncEnd {
    Complete,
    /// Files are still on their way.
    Incomplete,
    Failed,
    /// The user stopped it, or the system took the time away.
    Stopped,
}

#[uniffi::remote(Enum)]
pub enum SyncEvent {
    /// The user changed something here.
    LibraryChanged,
    /// Another device published.
    FolderChanged,
    /// The app began, or a folder or another setting was chosen.
    Wanted,
    /// The user is back in the app.
    Returned,
    Began,
    Ended(SyncEnd),
}

/// Says when the next sync is due that nobody asked for. It starts nothing: the app tells it what happens, asks after each time
/// when to sync, and does it then.
#[derive(uniffi::Object, Default)]
pub struct KoroSyncSchedule(Mutex<Schedule>);

#[uniffi::export]
impl KoroSyncSchedule {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::default()
    }

    pub fn tell(&self, event: SyncEvent) {
        self.0.lock().unwrap_or_else(PoisonError::into_inner).tell(event, Instant::now());
    }

    /// Seconds until then. None as long as there is no reason for one.
    pub fn due(&self) -> Option<f64> {
        let due = self.0.lock().unwrap_or_else(PoisonError::into_inner).due()?;
        Some(due.saturating_duration_since(Instant::now()).as_secs_f64())
    }

    /// Whether something here may not be published: what goes at once when the app is left.
    pub fn has_unpublished(&self) -> bool {
        self.0.lock().unwrap_or_else(PoisonError::into_inner).has_unpublished()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A plain folder behind the interface of the apps.
    struct Plain(koro_sync::DiskFolder);

    fn problem(error: FolderError) -> FolderProblem {
        match error {
            FolderError::AccessLost => FolderProblem::AccessLost,
            FolderError::Full => FolderProblem::Full,
            FolderError::Failed { reason } => FolderProblem::Failed { reason },
        }
    }

    impl SyncFolder for Plain {
        fn list(&self, prefix: String) -> std::result::Result<Vec<SharedFile>, FolderProblem> {
            koro_sync::SharedFolder::list(&self.0, &prefix).map_err(problem)
        }
        fn copy(&self, name: String, destination: PathBuf) -> std::result::Result<Copied, FolderProblem> {
            koro_sync::SharedFolder::copy(&self.0, &name, &destination).map_err(problem)
        }
        fn put(&self, file: PathBuf, name: String) -> std::result::Result<(), FolderProblem> {
            koro_sync::SharedFolder::put(&self.0, &file, &name).map_err(problem)
        }
        fn delete(&self, name: String) -> std::result::Result<(), FolderProblem> {
            koro_sync::SharedFolder::delete(&self.0, &name).map_err(problem)
        }
        fn wait(&self, _: f64) {}
    }

    /// Syncs again from inside of a sync.
    struct Again(Arc<KoroSync>, Arc<Plain>, Uuid);
    impl SyncListener for Again {
        fn step(&self, _: SyncStep) -> SyncPace {
            let options = SyncOptions { library: self.2, device_name: String::new(), syncs_audio: true, wish: None };
            let again = self.0.sync(self.1.clone(), options, Arc::new(Goes(SyncPace::Go)));
            if matches!(again, Err(SyncError::Busy)) { SyncPace::Go } else { SyncPace::Stop }
        }
    }

    struct Goes(SyncPace);
    impl SyncListener for Goes {
        fn step(&self, _: SyncStep) -> SyncPace {
            self.0
        }
    }

    #[test]
    fn the_apps_share_a_library() {
        let root = tempfile::tempdir().unwrap();
        let device = |name: &str| {
            let library = Arc::new(KoroLibrary::open(root.path().join(name)).unwrap());
            (Arc::new(KoroSync::new(library.clone())), library)
        };
        let ((mac, mine), (phone, other)) = (device("mac"), device("phone"));
        let shared = root.path().join("shared");
        std::fs::create_dir(&shared).unwrap();
        let folder = || Arc::new(Plain(koro_sync::DiskFolder::new(&shared)));
        assert!(matches!(mac.look(folder()).unwrap(), FolderState::Empty));
        let library = mac.create_library(folder()).unwrap();
        let options = || SyncOptions { library, device_name: "One".into(), syncs_audio: true, wish: None };
        let new =
            koro_library::FolderProperties { name: "Mine".into(), icon: "star".into(), continuous_playback: true };
        let id = mine.add_folder(new, None, None).unwrap();
        assert!(matches!(mac.sync(folder(), options(), Arc::new(Goes(SyncPace::Stop))), Err(SyncError::Cancelled)));
        mac.sync(folder(), options(), Arc::new(Goes(SyncPace::Go))).unwrap();
        let outcome = phone.sync(folder(), options(), Arc::new(Again(phone.clone(), folder(), library))).unwrap();
        assert!(outcome.is_complete && outcome.devices[0].name.as_deref() == Some("One"));
        assert_eq!(other.folder(id).unwrap().name, "Mine");
        assert!(mac.has_news(folder()).unwrap() && !phone.has_news(folder()).unwrap());

        let other = SyncOptions { library: Uuid::new_v4(), ..options() };
        assert!(matches!(mac.sync(folder(), other, Arc::new(Goes(SyncPace::Go))), Err(SyncError::OtherLibrary)));
        std::fs::remove_dir_all(&shared).unwrap();
        assert!(matches!(mac.look(folder()), Err(SyncError::AccessLost)));
    }
}
