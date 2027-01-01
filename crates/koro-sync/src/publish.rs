//! Publishes this device's library: first the objects the folder lacks, then the manifest that names them. Ending at any
//! point leaves whole objects and the manifest before; the next sync goes on from there.

use std::collections::{BTreeSet, HashSet};
use std::fs::{self, File};
use std::time::{SystemTime, UNIX_EPOCH};

use koro_library::{Library, Manifest, Need, Published, Time, Uuid};

use crate::Result;
use crate::fetch::{Fetch, is_empty, objects};
use crate::folder::SharedFolder;
use crate::layout::{self, object};
use crate::manifest::{DeviceManifest, Format, Header};
use crate::sync::{AUDIO_AT_ONCE, Options, Step, SyncObserver, tell};

/// A library that changes faster than it is published is published as it is the last time. The rest goes with the next sync.
const ATTEMPTS: usize = 5;

pub struct Publication {
    /// Whether there was anything new to tell.
    pub is_new: bool,
    /// Of the manifest that says what this device has now.
    pub hash: String,
    pub left_out: BTreeSet<Uuid>,
    /// Files that others found damaged, and that have not come to be looked at.
    pub unchecked: BTreeSet<Need>,
}

pub fn publish(
    library: &Library,
    folder: &dyn SharedFolder,
    fetch: &mut Fetch,
    suspects: &BTreeSet<String>,
    options: &Options,
    observer: &dyn SyncObserver,
) -> Result<Publication> {
    // The places noted last.
    library.store()?;
    let mut shared = objects(folder)?;
    let unchecked = check(library, fetch, suspects, &shared, options)?;
    let (manifest, left_out) = put_objects(library, folder, fetch, &mut shared, options, observer)?;
    let device = library.sync_device()?;
    let mut own = DeviceManifest {
        header: Header {
            format: Format::OWN,
            library: options.library,
            device,
            device_name: options.device_name.clone(),
            published_at: Time::default(),
        },
        damaged: fetch.damaged.iter().cloned().collect(),
        manifest,
    };
    let contents = own.contents()?;

    let listed: HashSet<String> = folder.list(layout::DEVICES)?.into_iter().map(|file| file.name).collect();
    let mut earlier = library.published()?;
    earlier.retain(|one| listed.contains(&layout::manifest(one.device, &one.hash)));
    let is_current = |one: &Published| {
        one.device == device && one.contents == contents && !one.is_deleted && !suspects.contains(&one.hash)
    };
    let current = earlier.iter().position(is_current).map(|index| earlier.remove(index));
    let is_new = current.is_none();
    let hash = if let Some(current) = current {
        current.hash
    } else {
        let since = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
        own.header.published_at = Time(since.as_millis() as i64);
        let file = fetch.place();
        own.write(&file)?;
        let hash = koro_book::hash_of_file(&mut File::open(&file)?)?;
        tell(observer, Step::Publishing { done: 1, total: 1 })?;
        library.note_published(&hash, &contents)?;
        folder.put(&file, &layout::manifest(device, &hash))?;
        hash
    };
    // Only its own, and only once the later one is there. The others have that now, so what cannot be deleted is no failure:
    // it says nothing new, and goes with the next sync.
    let is_gone = |one: &Published| folder.delete(&layout::manifest(one.device, &one.hash)).is_ok();
    let gone: Vec<_> = earlier.into_iter().filter(is_gone).map(|one| one.hash).collect();
    if !gone.is_empty() {
        let _ = library.note_unpublished(&gone);
    }
    Ok(Publication { is_new, hash, left_out, unchecked })
}

/// Looks at the files that others found damaged and this library has the contents of. They may have seen one that was not
/// whole yet, or it was mended since. Those that are damaged are among `fetch.damaged` afterwards.
fn check(
    library: &Library,
    fetch: &mut Fetch,
    suspects: &BTreeSet<String>,
    shared: &HashSet<String>,
    options: &Options,
) -> Result<BTreeSet<Need>> {
    if suspects.is_empty() {
        return Ok(BTreeSet::new());
    }
    let named = library.manifest()?.objects().into_iter().filter(|named| {
        let is_wanted = options.syncs_audio || !named.is_audio();
        is_wanted && suspects.contains(&named.hash) && shared.contains(&named.hash)
    });
    let mut unchecked: BTreeSet<_> = named.map(|o| Need { is_audio: o.is_audio(), hash: o.hash }).collect();
    for is_audio in [false, true] {
        let hashes = unchecked.iter().filter(|need| need.is_audio == is_audio).map(|need| need.hash.clone());
        for hashes in hashes.collect::<Vec<_>>().chunks(AUDIO_AT_ONCE) {
            fetch.bring_objects(hashes.iter().cloned(), is_audio)?;
            unchecked.retain(|need| fetch.path(&need.hash).is_none() && !fetch.damaged.contains(&need.hash));
            fetch.drop_objects(hashes);
        }
    }
    Ok(unchecked)
}

/// Puts what the folder lacks, and returns what can be said of the library then. Every object that is named is checked, whoever
/// put it: a folder can lose files.
fn put_objects(
    library: &Library,
    folder: &dyn SharedFolder,
    fetch: &mut Fetch,
    shared: &mut HashSet<String>,
    options: &Options,
    observer: &dyn SyncObserver,
) -> Result<(Manifest, BTreeSet<Uuid>)> {
    for attempt in 1.. {
        let mut manifest = library.manifest()?;
        let named = manifest.objects();
        let is_lacking = |hash: &String| !is_empty(hash) && (!shared.contains(hash) || fetch.damaged.contains(hash));
        let lacking: Vec<_> = named
            .iter()
            .filter(|object| (options.syncs_audio || !object.is_audio()) && is_lacking(&object.hash))
            .collect();
        let mut absent = HashSet::new();
        for (index, named) in lacking.iter().enumerate() {
            tell(observer, Step::Publishing { done: index, total: lacking.len() })?;
            // Records can share an object, and one of them can have it when another does not.
            let (is_there, is_damaged) = (shared.contains(&named.hash), fetch.damaged.contains(&named.hash));
            if is_there && !is_damaged {
                continue;
            }
            let Some(name) = object(&named.hash) else { continue };
            let file = fetch.place();
            if library.copy_object(named, &file)? {
                if is_damaged {
                    folder.delete(&name)?;
                }
                folder.put(&file, &name)?;
                fs::remove_file(&file)?;
                shared.insert(named.hash.clone());
                fetch.damaged.remove(&named.hash);
            } else if !is_there && named.is_required() {
                absent.insert((named.owner, named.hash.clone()));
            }
        }
        let owners: HashSet<Uuid> =
            absent.into_iter().filter(|(_, hash)| !shared.contains(hash)).map(|(owner, _)| owner).collect();
        if !owners.is_empty() && attempt < ATTEMPTS && library.manifest()? != manifest {
            // It changed meanwhile, and what the records named went.
            continue;
        }
        let left_out = manifest.leave_out(&owners);
        manifest.shared_audio =
            named.iter().filter(|o| o.is_audio() && shared.contains(&o.hash)).map(|o| o.hash.clone()).collect();
        return Ok((manifest, left_out.into_iter().collect()));
    }
    unreachable!("the last attempt returns")
}
