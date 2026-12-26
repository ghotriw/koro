use std::collections::{HashMap, HashSet};

use super::archive::EpubArchive;
use crate::book::{Resource, ResourceId};
use crate::report::*;

/// Resources of one book: each source path is read once and gets one ID.
pub struct ResourceStore {
    /// Of the manifest, by path.
    media_types: HashMap<String, String>,
    /// Paths the book encrypts.
    encrypted: HashSet<String>,
    ids: HashMap<String, ResourceId>,
    pub resources: Vec<Resource>,
}

impl ResourceStore {
    pub fn new(media_types: HashMap<String, String>, encrypted: HashSet<String>) -> Self {
        Self { media_types, encrypted, ids: HashMap::new(), resources: vec![] }
    }

    /// The ID of the file at `path`. A missing file has one too: its image keeps the description.
    pub fn register(
        &mut self,
        path: &str,
        source: Option<&str>,
        archive: &mut EpubArchive,
        report: &mut ImportReport,
    ) -> Result<ResourceId, ImportError> {
        if let Some(id) = self.ids.get(path) {
            return Ok(id.clone());
        }
        let id = format!("r{}", self.ids.len() + 1);
        self.ids.insert(path.into(), id.clone());
        let mut missing =
            |severity, why: String| report.add(severity, IssueKind::MissingResource, source, format!("{path} {why}"));
        if self.encrypted.contains(path) {
            missing(Severity::Loss, "is encrypted".into());
        } else if !archive.contains(path) {
            missing(Severity::Warning, "is not in the archive".into());
        } else {
            match archive.sha256(path) {
                Ok(hash) => {
                    let media_type = self.media_type(path);
                    self.resources.push(Resource { id: id.clone(), media_type, hash, path: path.into() });
                }
                Err(ImportError::UnreadableArchive(error)) => {
                    missing(Severity::Warning, format!("cannot be read: {error}"));
                }
                Err(error) => return Err(error),
            }
        }
        Ok(id)
    }

    fn media_type(&self, path: &str) -> String {
        if let Some(declared) = self.media_types.get(path).filter(|declared| !declared.is_empty()) {
            return declared.clone();
        }
        let name = match extension(path).as_str() {
            "png" => "image/png",
            "jpg" | "jpeg" => "image/jpeg",
            "gif" => "image/gif",
            "svg" => "image/svg+xml",
            "webp" => "image/webp",
            _ => "application/octet-stream",
        };
        name.into()
    }
}

/// In lowercase, without the dot; empty for none.
pub fn extension(path: &str) -> String {
    std::path::Path::new(path).extension().unwrap_or_default().to_string_lossy().to_lowercase()
}
