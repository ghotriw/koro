use std::collections::HashMap;
use std::fs::File;
use std::io::{BufReader, Read, Seek, Write};
use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};
use unicode_normalization::UnicodeNormalization;
use zip::ZipArchive;

use crate::book::Resource;
use crate::projection::hex;
use crate::report::{ImportError, ImportLimits};

/// Collapses `.` and `..` in a path inside an archive. `None` for one that leaves the archive, is absolute or holds a
/// NUL. The result is in Unicode's composed form (NFC): books name one file in both forms.
pub fn normalize(path: &str) -> Option<String> {
    let unified: String = path.nfc().map(|c| if c == '\\' { '/' } else { c }).collect();
    let mut start = unified.chars();
    let drive = start.next().is_some() && start.next() == Some(':');
    if unified.contains('\0') || unified.starts_with('/') || drive {
        return None;
    }
    let mut parts = vec![];
    for part in unified.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                parts.pop()?;
            }
            _ => parts.push(part),
        }
    }
    Some(parts.join("/"))
}

/// A reference found in a file of the archive.
#[derive(Debug, PartialEq, Eq)]
pub struct Reference {
    /// `None` when the reference leaves the archive.
    pub path: Option<String>,
    pub fragment: Option<String>,
}

/// Resolves `href`, found in `file`. A reference with only a fragment leads to `file` itself.
pub fn resolve(href: &str, file: &str) -> Reference {
    let href = href.trim();
    let (rest, fragment) = match href.split_once('#') {
        Some((rest, fragment)) => (rest, Some(percent_decode(fragment).nfc().collect())),
        None => (href, None),
    };
    let rest = rest.split('?').next().unwrap_or_default();
    if rest.is_empty() {
        return Reference { path: Some(file.into()), fragment };
    }
    let decoded = percent_decode(rest);
    let path = match (decoded.strip_prefix('/'), file.rsplit_once('/')) {
        (Some(from_root), _) => normalize(from_root),
        (None, Some((directory, _))) => normalize(&format!("{directory}/{decoded}")),
        (None, None) => normalize(&decoded),
    };
    Reference { path, fragment }
}

/// A text that is not valid percent encoding stays as it is.
fn percent_decode(text: &str) -> String {
    fn decode(text: &str) -> Option<String> {
        let mut bytes = text.bytes();
        let mut result = Vec::with_capacity(text.len());
        while let Some(byte) = bytes.next() {
            result.push(if byte == b'%' {
                let mut digit = || char::from(bytes.next()?).to_digit(16);
                (digit()? * 16 + digit()?) as u8
            } else {
                byte
            });
        }
        String::from_utf8(result).ok()
    }
    decode(text).unwrap_or_else(|| text.into())
}

/// A read-only view of an EPUB archive. Bytes are counted against the limits as they are read, so a declared size that
/// lies cannot defeat them.
pub struct EpubArchive {
    pub limits: ImportLimits,
    /// SHA-256 of the whole file.
    pub file_hash: String,
    archive: ZipArchive<BufReader<File>>,
    /// Indices of the files by normalized path.
    entries: HashMap<String, usize>,
    bytes_read: u64,
}

impl EpubArchive {
    pub fn open(path: &Path, limits: ImportLimits) -> Result<Self, ImportError> {
        let unreadable = |error: zip::result::ZipError| ImportError::UnreadableArchive(error.to_string());
        // Everything comes from one open file: another one can take its place at the path meanwhile.
        let mut file = File::open(path)?;
        let file_hash = hash_of_file(&mut file)?;
        file.rewind()?;
        let mut archive = ZipArchive::new(BufReader::new(file)).map_err(unreadable)?;
        if archive.len() > limits.entry_count {
            return Err(ImportError::ArchiveTooLarge(format!("more than {} entries", limits.entry_count)));
        }
        if archive.is_empty() {
            return Err(ImportError::UnreadableArchive("the archive is empty".into()));
        }
        let mut declared = 0u64;
        let mut entries = HashMap::new();
        for index in 0..archive.len() {
            let entry = archive.by_index_raw(index).map_err(unreadable)?;
            let name = entry.name().map_err(unreadable)?.into_owned();
            let path = normalize(&name).ok_or_else(|| ImportError::UnsafePath(name.clone()))?;
            if !entry.is_file() {
                continue;
            }
            if entry.size() > limits.entry_bytes {
                return Err(ImportError::ArchiveTooLarge(format!("{name} declares {} bytes", entry.size())));
            }
            declared = declared.saturating_add(entry.size());
            if declared > limits.total_bytes {
                let message = format!("the entries declare more than {} bytes", limits.total_bytes);
                return Err(ImportError::ArchiveTooLarge(message));
            }
            entries.insert(path, index);
        }
        Ok(Self { limits, file_hash, archive, entries, bytes_read: 0 })
    }

    pub fn contains(&self, path: &str) -> bool {
        self.entries.contains_key(path)
    }

    pub fn read(&mut self, path: &str) -> Result<Vec<u8>, ImportError> {
        let mut data = vec![];
        self.count(path, |bytes| {
            data.extend_from_slice(bytes);
            Ok(())
        })?;
        Ok(data)
    }

    /// The hash of one file. Nothing of it stays in memory.
    pub fn sha256(&mut self, path: &str) -> Result<String, ImportError> {
        let mut hasher = Sha256::new();
        self.count(path, |bytes| {
            hasher.update(bytes);
            Ok(())
        })?;
        Ok(hex(&hasher.finalize()))
    }

    /// Reads one file and counts it against the total, also when it turns out to be damaged.
    fn count(&mut self, path: &str, mut output: impl FnMut(&[u8]) -> std::io::Result<()>) -> Result<(), ImportError> {
        let left = self.limits.total_bytes - self.bytes_read;
        let mut size = 0;
        let done = self.stream(path, left.min(self.limits.entry_bytes), |bytes| {
            size += bytes.len() as u64;
            output(bytes)
        });
        self.bytes_read += size;
        done
    }

    /// Writes one file and returns the hash of its bytes. They were counted when the book was imported; the size of one
    /// entry stays limited.
    fn extract(&mut self, path: &str, mut file: File) -> Result<String, ImportError> {
        let mut hasher = Sha256::new();
        self.stream(path, self.limits.entry_bytes, |bytes| {
            hasher.update(bytes);
            file.write_all(bytes)
        })?;
        Ok(hex(&hasher.finalize()))
    }

    /// Hands one file to `output` in pieces, up to `limit` bytes, and checks the CRC at its end.
    fn stream(
        &mut self,
        path: &str,
        limit: u64,
        mut output: impl FnMut(&[u8]) -> std::io::Result<()>,
    ) -> Result<(), ImportError> {
        let unreadable = |error: &dyn std::fmt::Display| ImportError::UnreadableArchive(format!("{path}: {error}"));
        let &index = self.entries.get(path).ok_or_else(|| ImportError::MissingFile(path.into()))?;
        let mut entry = self.archive.by_index(index).map_err(|error| unreadable(&error))?;
        let mut buffer = vec![0; 64 * 1024];
        let mut size = 0;
        loop {
            let count = entry.read(&mut buffer).map_err(|error| unreadable(&error))?;
            if count == 0 {
                return Ok(());
            }
            size += count as u64;
            if size > limit {
                let message = format!("{path} unpacks to more than the import allows");
                return Err(ImportError::ArchiveTooLarge(message));
            }
            output(&buffer[..count])?;
        }
    }
}

/// The archive of an imported book. It stays open, so that the library can take one resource after another out of it
/// while it saves the book.
pub struct BookArchive(pub(super) EpubArchive);

impl BookArchive {
    /// Writes the resource to a file in `directory` named by its hash and returns its path. A file that does not match
    /// the hash the import recorded is removed and reported. An existing file of that name stays.
    pub fn write(&mut self, resource: &Resource, directory: &Path) -> Result<PathBuf, ImportError> {
        let destination = directory.join(&resource.hash);
        if destination.exists() {
            return Ok(destination);
        }
        let partial = directory.join(format!("{}.partial", resource.hash));
        let written = File::create(&partial)
            .map_err(ImportError::from)
            .and_then(|file| self.0.extract(&resource.path, file))
            .and_then(|hash| {
                if hash != resource.hash {
                    return Err(ImportError::ResourceHashMismatch(resource.path.clone()));
                }
                Ok(std::fs::rename(&partial, &destination)?)
            });
        if written.is_err() {
            let _ = std::fs::remove_file(&partial);
        }
        written.map(|()| destination)
    }
}

/// SHA-256 of what is left to read of the file, as lowercase hex.
pub fn hash_of_file(file: &mut File) -> std::io::Result<String> {
    let mut hasher = Sha256::new();
    let mut buffer = vec![0; 1 << 20];
    loop {
        match file.read(&mut buffer)? {
            0 => return Ok(hex(&hasher.finalize())),
            count => hasher.update(&buffer[..count]),
        }
    }
}
