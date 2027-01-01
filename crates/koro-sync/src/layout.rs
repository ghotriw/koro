//! The names of the files, and the library a folder holds.

use std::fs;

use koro_library::{Library, Uuid};

use crate::Result;
use crate::folder::SharedFolder;

pub const LIBRARY: &str = "library/";
pub const DEVICES: &str = "devices/";
pub const OBJECTS: &str = "objects/";

/// None when it is no SHA-256: the hash comes from another device, and must not lead out of the folder.
pub fn object(hash: &str) -> Option<String> {
    is_hash(hash).then(|| format!("{OBJECTS}{}/{hash}", &hash[..2]))
}

pub fn manifest(device: Uuid, hash: &str) -> String {
    format!("{DEVICES}{device}/{hash}.gz")
}

/// The device and the hash in the name of a manifest. None for a file that somebody else put there.
pub fn parse_manifest(name: &str) -> Option<(Uuid, String)> {
    let (device, file) = name.strip_prefix(DEVICES)?.split_once('/')?;
    let hash = file.strip_suffix(".gz").filter(|hash| is_hash(hash))?;
    Some((parse_id(device)?, hash.into()))
}

/// The hash in the name of an object.
pub fn parse_object(name: &str) -> Option<&str> {
    let hash = name.rsplit('/').next()?;
    (object(hash)? == name).then_some(hash)
}

/// Only as Koro writes it, so that every ID has one name.
fn parse_id(text: &str) -> Option<Uuid> {
    Uuid::parse_str(text).ok().filter(|id| id.to_string() == text)
}

fn is_hash(text: &str) -> bool {
    text.len() == 64 && text.bytes().all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
}

/// What a folder the user chose holds. Nothing is made in it before they say so.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FolderState {
    Empty,
    Library(Uuid),
    /// Files of a library whose own file has not come yet.
    Arriving,
    /// Two were created, each on a device that did not know of the other. The user has to choose another folder.
    SeveralLibraries,
    /// Files that are not Koro's.
    OtherFiles,
}

pub fn look(folder: &dyn SharedFolder) -> Result<FolderState> {
    let files = folder.list("")?;
    let id = |name: &str| parse_id(name.strip_prefix(LIBRARY)?.strip_suffix(".json")?);
    let libraries: Vec<_> = files.iter().filter_map(|file| id(&file.name)).collect();
    let is_folder =
        |name: &str| name.ends_with('/') && [LIBRARY, DEVICES, OBJECTS].iter().any(|own| name.starts_with(own));
    let is_own = |name: &str| parse_manifest(name).is_some() || parse_object(name).is_some() || is_folder(name);
    Ok(match libraries[..] {
        [id] => FolderState::Library(id),
        [] if files.is_empty() => FolderState::Empty,
        [] if files.iter().all(|file| is_own(&file.name)) => FolderState::Arriving,
        [] => FolderState::OtherFiles,
        _ => FolderState::SeveralLibraries,
    })
}

/// Makes an empty folder the place of a library, and returns the library's ID. `library` is only asked for a place to write.
pub fn create_library(library: &Library, folder: &dyn SharedFolder) -> Result<Uuid> {
    let state = look(folder)?;
    if state != FolderState::Empty {
        return Err(crate::Error::NoLibrary(state));
    }
    let id = Uuid::new_v4();
    let file = library.place_to_make(&format!("{id}.json"));
    fs::write(&file, format!("{{\"id\":\"{id}\"}}\n"))?;
    let put = folder.put(&file, &format!("{LIBRARY}{id}.json"));
    let _ = fs::remove_file(&file);
    put?;
    Ok(id)
}
