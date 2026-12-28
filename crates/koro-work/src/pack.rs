//! What a model consists of and where it is loaded from: the manifests in `manifests/`.

use std::collections::HashSet;

use serde::Deserialize;

/// A model published on Hugging Face, pinned to one commit.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct Pack {
    /// Names its folder, and for an engine the beginning of its voices.
    pub id: String,
    /// Names the model in the audio it made, on all systems the same. A pack that only holds other files keeps it.
    pub version: String,
    pub repository: String,
    /// The commit.
    pub revision: String,
    /// What the system adds beside the files once the model was used: Core ML compiles its packages.
    pub unpacked: u64,
    pub files: Vec<PackFile>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct PackFile {
    pub path: String,
    pub size: u64,
    pub sha256: String,
}

/// Notes in the folder which pack it is.
pub(crate) const MARKER: &str = ".installed";

impl Pack {
    /// Those of this system.
    pub fn all() -> Vec<Self> {
        let manifests: &[&str] = if cfg!(target_vendor = "apple") {
            &[include_str!("../manifests/phonon-apple.json"), include_str!("../manifests/aligner-apple.json")]
        } else {
            &[include_str!("../manifests/phonon-cpu.json"), include_str!("../manifests/aligner-cpu.json")]
        };
        manifests.iter().map(|manifest| Self::parse(manifest).expect("a test reads them")).collect()
    }

    /// Refuses a manifest whose paths lead out of the folder of the model.
    pub fn parse(json: &str) -> Result<Self, String> {
        let pack: Self = serde_json::from_str(json).map_err(|error| error.to_string())?;
        let is_hex = |text: &str, length| {
            text.len() == length && text.bytes().all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
        };
        let is_safe = |path: &str| path.split('/').all(|part| !matches!(part, "" | "." | "..")) && !path.contains('\\');
        let require = |fits: bool, what: &str| if fits { Ok(()) } else { Err(format!("bad {what}")) };
        // They name folders that are deleted later.
        require(is_safe(&pack.id) && !pack.id.contains('/') && !pack.id.starts_with('.'), "id")?;
        require(is_hex(&pack.revision, 40), "revision")?;
        require(!pack.version.is_empty(), "version")?;
        require(is_safe(&pack.repository) && pack.repository.split('/').count() == 2, "repository")?;
        require(!pack.files.is_empty(), "list of files")?;
        let mut seen = HashSet::new();
        for file in &pack.files {
            require(is_safe(&file.path) && file.path != MARKER && seen.insert(&file.path), &file.path)?;
            require(file.size > 0 && is_hex(&file.sha256, 64), &file.path)?;
        }
        Ok(pack)
    }

    /// Of all files, to be loaded.
    pub fn size(&self) -> u64 {
        self.files.iter().map(|file| file.size).sum()
    }

    pub fn url(&self, file: &PackFile) -> String {
        let mut url = format!("https://huggingface.co/{}/resolve/{}/", self.repository, self.revision);
        for byte in file.path.bytes() {
            match byte {
                b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' | b'/' => url.push(byte.into()),
                _ => url.push_str(&format!("%{byte:02X}")),
            }
        }
        url
    }
}
