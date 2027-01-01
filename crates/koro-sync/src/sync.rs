//! One whole sync: takes what the other devices published, then publishes this one's library. Nothing is remembered between
//! two of them but what the library itself knows, so one may end at any point.

use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use koro_library::{Library, Manifest, Merged, Need, Object, Objects, Time, Uuid};

use crate::fetch::{Fetch, Wanted};
use crate::folder::SharedFolder;
use crate::layout::{self, FolderState, look};
use crate::manifest::{DeviceManifest, Unreadable};
use crate::publish::{self, Publication};
use crate::{Error, Result, clean};

/// So much audio is copied here at once, before the library takes it: a phone may not have room for all of it twice.
pub const AUDIO_AT_ONCE: usize = 16;

#[derive(Debug, Clone)]
pub struct Options {
    /// The library this device shares.
    pub library: Uuid,
    /// What the other devices call this one.
    pub device_name: String,
    /// Off, this device puts no audio in the folder and fetches none for an entry without a file. Audio that replaces a file
    /// here still comes: its record waits for it.
    pub syncs_audio: bool,
    /// How long to wait for downloads when nothing comes any more.
    pub patience: Duration,
    pub wish: Option<Wish>,
}

/// What the user asked for beside the sync. Both delete something for good, once the rest is done.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Wish {
    /// All objects that an earlier sync found unneeded.
    CleanUp,
    /// A device that is used no more. `anyway`: also when something of it is not here.
    Forget { device: Uuid, anyway: bool },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Step {
    Fetching { done: usize, total: usize },
    Merging,
    Publishing { done: usize, total: usize },
    Cleaning,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Pace {
    Go,
    /// There is little time, as when the app is left: what is here is published, and downloads are left for later.
    Hurry,
    Stop,
}

pub trait SyncObserver: Send + Sync {
    fn step(&self, step: Step) -> Pace;
}

/// Whether to hurry.
pub fn tell(observer: &dyn SyncObserver, step: Step) -> Result<bool> {
    match observer.step(step) {
        Pace::Go => Ok(false),
        Pace::Hurry => Ok(true),
        Pace::Stop => Err(Error::Cancelled),
    }
}

/// Goes on to the end.
pub struct Silent;

impl SyncObserver for Silent {
    fn step(&self, _: Step) -> Pace {
        Pace::Go
    }
}

/// Of a device with several manifests, the last of these that is true of one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum DeviceState {
    Merged,
    Damaged,
    /// Koro has to be updated here, or there when it is not newer.
    OtherFormat {
        is_newer: bool,
    },
    /// A manifest is not on this device yet. The sync is not complete then, whatever the others are.
    Coming,
}

/// Another device in the folder.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SeenDevice {
    pub id: Uuid,
    /// None until its manifest could be read.
    pub name: Option<String>,
    pub published_at: Option<Time>,
    pub state: DeviceState,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Outcome {
    pub devices: Vec<SeenDevice>,
    /// What could not be had, also to look at a file that another device found damaged. Audio that is not fetched on purpose is not among it.
    pub missing: BTreeSet<Need>,
    /// As in `Merged`.
    pub blocked: BTreeSet<Uuid>,
    /// Folders and entries here whose contents are missing or damaged, so that nobody could take them.
    pub left_out: BTreeSet<Uuid>,
    /// Whether there was anything new to tell the others.
    pub has_published: bool,
    /// None when a device said something that could not be read, or there was no time.
    pub space: Option<Space>,
    /// Why the device is still there that was to be forgotten.
    pub kept: Option<Kept>,
}

/// The sizes of the objects in the folder.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Space {
    pub total: u64,
    /// Of those that no device names.
    pub unneeded: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kept {
    /// It shared something that is not here: a file that has not come, or a recording of its own.
    HasMore,
    /// Its manifest is not here, or another one came during the sync.
    Arriving,
    /// Its manifest is damaged or of another format.
    Unusable,
}

/// What the other devices say.
pub struct Others {
    pub manifests: Vec<DeviceManifest>,
    /// The hashes of the files those were read from, and of the one this device says now.
    pub read: HashSet<String>,
}

impl Outcome {
    /// Another sync can bring nothing more, unless somebody publishes.
    pub fn is_complete(&self) -> bool {
        self.missing.is_empty() && self.devices.iter().all(|device| device.state != DeviceState::Coming)
    }
}

pub fn sync(
    library: &Library,
    folder: &dyn SharedFolder,
    options: &Options,
    observer: &dyn SyncObserver,
) -> Result<Outcome> {
    match look(folder)? {
        FolderState::Library(id) if id == options.library => {}
        FolderState::Library(found) => return Err(Error::OtherLibrary { found }),
        state => return Err(Error::NoLibrary(state)),
    }
    let mut fetch = Fetch::new(library, folder, observer, options.patience)?;
    let (mut others, devices) = read_others(library, folder, &mut fetch, options.library)?;
    let merged = merge_all(library, &mut others.manifests, &mut fetch, options, observer)?;
    let suspects = others.manifests.iter().flat_map(|other| other.damaged.iter().cloned()).collect();
    let Publication { is_new, hash, left_out, unchecked } =
        publish::publish(library, folder, &mut fetch, &suspects, options, observer)?;
    let mut missing = merged.needs;
    missing.extend(unchecked);
    others.read.insert(hash);
    let (blocked, has_published) = (merged.blocked, is_new);
    let mut outcome = Outcome { devices, missing, blocked, left_out, has_published, space: None, kept: None };

    if let Some(Wish::Forget { device, anyway }) = options.wish {
        match clean::forget(library, folder, &others, &outcome, device, anyway)? {
            Err(kept) => outcome.kept = Some(kept),
            Ok(gone) => {
                outcome.devices.retain(|seen| seen.id != device);
                // The folder can go on listing those. Another one that it publishes now counts like any other.
                others.manifests.retain(|theirs| theirs.header.device != device);
                others.read.extend(gone);
            }
        }
    }
    // All is published, so whatever goes wrong from here on is no failure.
    let goes_on = || observer.step(Step::Cleaning) == Pace::Go;
    if outcome.devices.iter().all(|device| device.state == DeviceState::Merged) && goes_on() {
        let since = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
        let now = Time(since.as_millis() as i64);
        let known = (options.library, &others);
        let at_once = options.wish == Some(Wish::CleanUp);
        outcome.space = clean::clean(library, folder, known, now, at_once, &goes_on).unwrap_or(None);
    }
    Ok(outcome)
}

/// The manifests in the folder that this library did not publish itself, by their hashes. Another one than at the last sync is
/// something new.
pub fn others(library: &Library, folder: &dyn SharedFolder) -> Result<HashSet<String>> {
    let mut hashes: HashSet<_> =
        folder.list(layout::DEVICES)?.iter().filter_map(|file| Some(layout::parse_manifest(&file.name)?.1)).collect();
    for published in library.published()? {
        hashes.remove(&published.hash);
    }
    Ok(hashes)
}

/// The manifests this library did not publish itself, and the devices they are of. Every one is taken, and it does not matter
/// which of a device's is the latest: an older one only says less.
fn read_others(
    library: &Library,
    folder: &dyn SharedFolder,
    fetch: &mut Fetch,
    shared: Uuid,
) -> Result<(Others, Vec<SeenDevice>)> {
    let known: HashSet<String> = library.published()?.into_iter().map(|published| published.hash).collect();
    let files = folder.list(layout::DEVICES)?;
    let others = files.iter().filter_map(|file| Some((file, layout::parse_manifest(&file.name)?)));
    let others: Vec<_> = others.filter(|(_, (_, hash))| !known.contains(hash)).collect();
    let device = library.sync_device()?;
    if others.iter().any(|(_, (id, _))| *id == device) {
        // A later state of this library wrote it, or a copy on another device. From now on it is another device's.
        library.renew_sync_device()?;
    }
    let wanted = others.iter().map(|(file, (_, hash))| Wanted { name: file.name.clone(), hash: hash.clone() });
    fetch.bring(wanted.collect(), false)?;

    let mut said = Others { manifests: vec![], read: HashSet::new() };
    let mut devices: BTreeMap<Uuid, SeenDevice> = BTreeMap::new();
    for (_, (id, hash)) in others {
        let mut seen = SeenDevice { id, name: None, published_at: None, state: DeviceState::Coming };
        let header = match fetch.path(&hash).map(|path| DeviceManifest::read(path)).transpose()? {
            Some(Ok(theirs)) if theirs.header.library == shared && theirs.header.device == id => {
                seen.state = DeviceState::Merged;
                let header = theirs.header.clone();
                said.manifests.push(theirs);
                said.read.insert(hash.clone());
                Some(header)
            }
            Some(Err(Unreadable::OtherFormat(header))) => {
                seen.state = DeviceState::OtherFormat { is_newer: header.format.is_newer() };
                Some(header)
            }
            Some(_) => {
                // The next manifest of this device tells the others, and the one that wrote it puts it again.
                fetch.damaged.insert(hash.clone());
                seen.state = DeviceState::Damaged;
                None
            }
            None => {
                if fetch.damaged.contains(&hash) {
                    seen.state = DeviceState::Damaged;
                }
                None
            }
        };
        fetch.drop_objects(&[hash]);
        if let Some(header) = header {
            (seen.name, seen.published_at) = (Some(header.device_name), Some(header.published_at));
        }
        // Of a device with several: the name from the latest, and whatever is wrong with any of them.
        let device = devices.entry(id).or_insert_with(|| seen.clone());
        let state = device.state.max(seen.state);
        if seen.published_at > device.published_at {
            *device = seen;
        }
        device.state = state;
    }
    Ok((said, devices.into_values().collect()))
}

/// The texts of every device first, then the audio that is missing here, which can take much longer.
fn merge_all(
    library: &Library,
    published: &mut [DeviceManifest],
    fetch: &mut Fetch,
    options: &Options,
    observer: &dyn SyncObserver,
) -> Result<Merged> {
    let merge = |theirs: &Manifest, fetch: &Fetch| {
        tell(observer, Step::Merging)?;
        Ok(library.merge(theirs, fetch)?)
    };
    // One device can know that audio was shared when another does not, and what plays here waits for it then.
    let shared: BTreeSet<String> =
        published.iter().flat_map(|theirs| theirs.manifest.shared_audio.iter().cloned()).collect();
    published.iter_mut().for_each(|theirs| theirs.manifest.shared_audio.clone_from(&shared));

    let mut lasting = vec![];
    for theirs in published.iter().map(|theirs| &theirs.manifest) {
        let merged = loop {
            let merged = merge(theirs, fetch)?;
            let texts = merged.needs.iter().filter(|need| !need.is_audio).map(|need| need.hash.clone());
            // The data of a book names its images, so there can be more to ask for.
            if fetch.bring_objects(texts, false)? == 0 {
                break merged;
            }
        };
        lasting.push(bring_audio(&merged.replacing, fetch, |fetch| merge(theirs, fetch))?.unwrap_or(merged));
    }
    // What one device's manifest lacked can have come with another's.
    if published.len() > 1 && lasting.iter().any(|merged| *merged != Merged::default()) {
        lasting = published.iter().map(|theirs| merge(&theirs.manifest, fetch)).collect::<Result<_>>()?;
    }
    let mut all = Merged::default();
    for Merged { mut needs, replacing, blocked } in lasting {
        needs.retain(|need| !need.is_audio || replacing.contains(&need.hash));
        all.needs.extend(needs);
        all.blocked.extend(blocked);
    }

    // Files that the library's own records lack, covers too. Asked once, however many devices name them, and also when no
    // other device does any more.
    if options.syncs_audio {
        library.ask_for_lost_audio(&|hash| fetch.find(hash) != Object::Missing)?;
    }
    let own = library.manifest()?;
    let mut merged = merge(&own, fetch)?;
    let covers = merged.needs.iter().filter(|need| !need.is_audio).map(|need| need.hash.clone());
    if fetch.bring_objects(covers, false)? > 0 {
        merged = merge(&own, fetch)?;
    }
    // Audio that nobody ever put in the folder is not on its way.
    let is_coming = |hash: &String| shared.contains(hash) || fetch.find(hash) != Object::Missing;
    let audio = merged.needs.iter().filter(|need| options.syncs_audio && need.is_audio && is_coming(&need.hash));
    let audio: BTreeSet<String> = audio.map(|need| need.hash.clone()).collect();
    merged = bring_audio(&audio, fetch, |fetch| merge(&own, fetch))?.unwrap_or(merged);
    merged.needs.retain(|need| !need.is_audio || audio.contains(&need.hash));
    all.needs.extend(merged.needs);
    Ok(all)
}

/// A few files at a time, each of which is removed once `merge` has given it to the library. None when nothing came.
fn bring_audio(
    hashes: &BTreeSet<String>,
    fetch: &mut Fetch,
    merge: impl Fn(&Fetch) -> Result<Merged>,
) -> Result<Option<Merged>> {
    let hashes: Vec<_> = hashes.iter().cloned().collect();
    let mut merged = None;
    for hashes in hashes.chunks(AUDIO_AT_ONCE) {
        if fetch.bring_objects(hashes.iter().cloned(), true)? > 0 {
            merged = Some(merge(fetch)?);
            fetch.drop_objects(hashes);
        }
    }
    Ok(merged)
}
