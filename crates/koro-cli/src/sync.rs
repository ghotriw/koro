//! Shares a library through a plain folder, as the devices do.

use std::path::Path;
use std::time::{Duration, Instant};

use koro_library::Library;
use koro_sync::{DiskFolder, FolderState, Options, Silent, create_library, look};

use crate::Result;

/// The folder has to be empty or hold a library of Koro already.
pub fn sync(library: &Path, folder: &Path, syncs_audio: bool) -> Result<()> {
    let name = library.display().to_string();
    let (library, folder) = (Library::open(library)?, DiskFolder::new(folder));
    let shared = match look(&folder)? {
        FolderState::Library(id) => id,
        _ => create_library(&library, &folder)?,
    };
    let options = Options { library: shared, device_name: name, syncs_audio, patience: Duration::ZERO, wish: None };
    let started = Instant::now();
    let outcome = koro_sync::sync(&library, &folder, &options, &Silent)?;
    println!("library {shared}, synced in {:.2} s", started.elapsed().as_secs_f64());
    for device in &outcome.devices {
        println!("{} {}: {:?}", device.id, device.name.as_deref().unwrap_or("?"), device.state);
    }
    println!(
        "{}, {} files missing, {} entries blocked, {} records left out",
        if outcome.has_published { "published" } else { "nothing new to publish" },
        outcome.missing.len(),
        outcome.blocked.len(),
        outcome.left_out.len()
    );
    Ok(())
}
