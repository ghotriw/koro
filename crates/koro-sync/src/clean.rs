//! Takes out of the folder what nobody needs: a device the user gave up, and objects that no device names any more. Both are for
//! good, on every device, so they need to know what every device says.

use std::collections::{HashMap, HashSet};

use koro_library::{Library, Time, Uuid};

use crate::Result;
use crate::folder::SharedFolder;
use crate::layout::{DEVICES, OBJECTS, parse_manifest, parse_object};
use crate::sync::{DeviceState, Kept, Others, Outcome, Space};

/// Deletes the manifests of a device, which would keep its files for ever. Without `anyway` only when all it shared is here and
/// published: says why it was not done, or the hashes of those that are gone.
pub fn forget(
    library: &Library,
    folder: &dyn SharedFolder,
    others: &Others,
    outcome: &Outcome,
    device: Uuid,
    anyway: bool,
) -> Result<Result<HashSet<String>, Kept>> {
    let listed = folder.list(&format!("{DEVICES}{device}/"))?;
    let listed: Vec<_> = listed.iter().filter_map(|file| Some((&file.name, parse_manifest(&file.name)?.1))).collect();
    if !anyway {
        match outcome.devices.iter().find(|seen| seen.id == device).map(|seen| seen.state) {
            Some(DeviceState::Damaged | DeviceState::OtherFormat { .. }) => return Ok(Err(Kept::Unusable)),
            Some(DeviceState::Coming) => return Ok(Err(Kept::Arriving)),
            Some(DeviceState::Merged) | None => {}
        }
        // The merge and the publication can have taken long.
        if listed.iter().any(|(_, hash)| !others.read.contains(hash)) {
            return Ok(Err(Kept::Arriving));
        }
        let missing: HashSet<_> = outcome.missing.iter().map(|need| &need.hash).collect();
        for theirs in others.manifests.iter().filter(|theirs| theirs.header.device == device) {
            // What is not whole here is not published, so nobody else would know of it.
            let is_lacking = theirs
                .manifest
                .objects()
                .iter()
                .any(|object| missing.contains(&object.hash) || outcome.left_out.contains(&object.owner));
            if is_lacking || library.lacks_something_of(&theirs.manifest)? {
                return Ok(Err(Kept::HasMore));
            }
        }
    }
    for (name, _) in &listed {
        folder.delete(name)?;
    }
    Ok(Ok(listed.into_iter().map(|(_, hash)| hash).collect()))
}

/// Deletes the objects that nobody has needed for long enough, or with `at_once` all that an earlier look had found: one that is
/// new can have been put a moment ago, by a device whose manifest is still to come.
///
/// None when it is not known what is needed. Then nothing is deleted.
pub fn clean(
    library: &Library,
    folder: &dyn SharedFolder,
    (shared, others): (Uuid, &Others),
    now: Time,
    at_once: bool,
    goes_on: &dyn Fn() -> bool,
) -> Result<Option<Space>> {
    // The objects first and the manifests after them: an object whose manifest arrives in between is not on the list, or the
    // manifest is one that was not read.
    let files = folder.list(OBJECTS)?;
    let sizes: HashMap<&str, _> = files.iter().filter_map(|file| Some((parse_object(&file.name)?, file))).collect();
    // The folder can go on listing what was deleted. An earlier manifest of this device that could not be deleted names what nobody here
    // knows any more, and the others still read it.
    let published = library.published()?.into_iter().filter(|published| published.is_deleted);
    let deleted: HashSet<String> = published.map(|published| published.hash).collect();
    let is_known = |(_, hash): (Uuid, String)| deleted.contains(&hash) || others.read.contains(&hash);
    if !folder.list(DEVICES)?.iter().filter_map(|file| parse_manifest(&file.name)).all(is_known) {
        return Ok(None);
    }
    // Of the library and not of what it published: what it could not publish is needed too.
    let mut needed = library.manifest()?.objects();
    needed.extend(others.manifests.iter().flat_map(|theirs| theirs.manifest.objects()));
    let needed: HashSet<_> = needed.iter().map(|object| object.hash.as_str()).collect();

    let unneeded: HashSet<String> =
        sizes.keys().filter(|hash| !needed.contains(*hash)).map(|&hash| hash.into()).collect();
    let (known, due) = library.watch_unneeded(shared, &unneeded, now)?;
    let mut deleted = vec![];
    for hash in if at_once { known } else { due } {
        if !goes_on() {
            break;
        }
        // What cannot be deleted now goes another time.
        if folder.delete(&sizes[hash.as_str()].name).is_ok() {
            deleted.push(hash);
        }
    }
    if !deleted.is_empty() {
        library.forget_unneeded(&deleted)?;
    }
    let left = || sizes.iter().filter(|(hash, _)| !deleted.iter().any(|gone| gone == *hash));
    Ok(Some(Space {
        total: left().map(|(_, file)| file.size).sum(),
        unneeded: left().filter(|(hash, _)| unneeded.contains(**hash)).map(|(_, file)| file.size).sum(),
    }))
}
