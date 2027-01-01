//! A plain folder: everything in it is here. For tests and for `koro-cli`.

use std::fs;
use std::io::{Error, ErrorKind};
use std::path::{Path, PathBuf};
use std::time::Duration;

use koro_library::Uuid;

use crate::folder::{Copied, FolderError, Result, SharedFile, SharedFolder};

pub struct DiskFolder {
    root: PathBuf,
}

impl DiskFolder {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self { root: root.into() }
    }

    fn failed(&self, error: Error) -> FolderError {
        if !self.root.is_dir() {
            return FolderError::AccessLost;
        }
        match error.kind() {
            ErrorKind::StorageFull | ErrorKind::QuotaExceeded => FolderError::Full,
            _ => FolderError::Failed { reason: error.to_string() },
        }
    }

    fn add_files(&self, folder: &Path, name: &str, files: &mut Vec<SharedFile>) -> std::io::Result<()> {
        let before = files.len();
        for item in fs::read_dir(folder)? {
            let item = item?;
            let own = item.file_name().to_string_lossy().into_owned();
            // Files of the system, and those that are not whole yet.
            if own.starts_with('.') {
                continue;
            }
            let name = format!("{name}{own}");
            if item.file_type()?.is_dir() {
                self.add_files(&item.path(), &format!("{name}/"), files)?;
            } else {
                files.push(SharedFile { name, size: item.metadata()?.len() });
            }
        }
        if files.len() == before && !name.is_empty() {
            files.push(SharedFile { name: name.into(), size: 0 });
        }
        Ok(())
    }
}

impl SharedFolder for DiskFolder {
    fn list(&self, prefix: &str) -> Result<Vec<SharedFile>> {
        let mut files = vec![];
        self.add_files(&self.root, "", &mut files).map_err(|error| self.failed(error))?;
        files.retain(|file| file.name.starts_with(prefix));
        files.sort_by(|one, two| one.name.cmp(&two.name));
        Ok(files)
    }

    fn copy(&self, name: &str, destination: &Path) -> Result<Copied> {
        match fs::copy(self.root.join(name), destination) {
            Ok(_) => Ok(Copied::Here),
            Err(error) if error.kind() == ErrorKind::NotFound && self.root.is_dir() => Ok(Copied::Missing),
            Err(error) => Err(self.failed(error)),
        }
    }

    fn put(&self, file: &Path, name: &str) -> Result<()> {
        let destination = self.root.join(name);
        if destination.exists() {
            return Ok(());
        }
        let unfinished = self.root.join(format!(".{}", Uuid::new_v4()));
        let put = || {
            // Never the folder itself: one that is gone must not come back empty.
            fs::metadata(&self.root)?;
            fs::create_dir_all(destination.parent().unwrap_or(&self.root))?;
            fs::copy(file, &unfinished)?;
            fs::File::open(&unfinished)?.sync_all()?;
            fs::rename(&unfinished, &destination)
        };
        put().map_err(|error| {
            let _ = fs::remove_file(&unfinished);
            self.failed(error)
        })
    }

    fn delete(&self, name: &str) -> Result<()> {
        match fs::remove_file(self.root.join(name)) {
            Err(error) if error.kind() != ErrorKind::NotFound || !self.root.is_dir() => Err(self.failed(error)),
            _ => Ok(()),
        }
    }

    fn wait(&self, _: Duration) {}
}
