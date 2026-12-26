//! What an import may do, what stops it and what it has to say.

use crate::book::ChapterId;

/// Bounds on what an imported file may unpack to. The file is untrusted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportLimits {
    /// The sum of the declared sizes of all entries, and of the bytes actually read.
    pub total_bytes: u64,
    /// One entry, declared and actually read.
    pub entry_bytes: u64,
    pub entry_count: usize,
    /// Nesting of one XML document.
    pub xml_depth: usize,
}

impl Default for ImportLimits {
    fn default() -> Self {
        Self { total_bytes: 512 << 20, entry_bytes: 128 << 20, entry_count: 20_000, xml_depth: 256 }
    }
}

/// Why an import failed. The importer never guesses what an unreadable file could mean.
#[derive(Debug, thiserror::Error)]
pub enum ImportError {
    #[error("cancelled")]
    Cancelled,
    /// The file is no ZIP archive, or its directory or an entry cannot be read.
    #[error("the file is not a readable EPUB archive: {0}")]
    UnreadableArchive(String),
    /// A path of the archive or of a reference in the package leaves the archive.
    #[error("the EPUB refers to a path outside the archive: {0}")]
    UnsafePath(String),
    #[error("the EPUB unpacks to more than the import allows: {0}")]
    ArchiveTooLarge(String),
    #[error("the EPUB has no file {0}")]
    MissingFile(String),
    #[error("{path} is not well-formed XML (line {line}, column {column}): {message}")]
    UnparsableXml { path: String, line: u32, column: u32, message: String },
    /// `container.xml` or the package document lacks something the import needs.
    #[error("{path}: {message}")]
    InvalidPackage { path: String, message: String },
    /// The text of these documents is encrypted. Encrypted fonts alone never cause this.
    #[error("the EPUB is protected by DRM: the text of {} is encrypted", .0.join(", "))]
    DrmProtected(Vec<String>),
    /// A file of the archive does not have the bytes the import hashed.
    #[error("{0} changed while the book was being saved")]
    ResourceHashMismatch(String),
    #[error(transparent)]
    Io(#[from] std::io::Error),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Severity {
    /// Information the book had is not in the result, or is reduced to readable text.
    Loss,
    /// The source is inconsistent and the importer repaired it.
    Warning,
    /// Worth knowing, nothing lost.
    Note,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IssueKind {
    UnsupportedElement,
    DroppedFormatting,
    HiddenText,
    MissingResource,
    ExternalResource,
    UnsafeReference,
    BrokenLink,
    MissingAnchor,
    DuplicateAnchor,
    DetachedNoteLink,
    EmptyNoteLabel,
    Numbering,
    Contents,
    Spine,
    Metadata,
    Encryption,
    SoftHyphen,
}

/// What an import changed, dropped or repaired. It does not stop the import.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportIssue {
    pub severity: Severity,
    pub kind: IssueKind,
    /// The source file, when the issue belongs to one.
    pub path: Option<String>,
    /// What it is about: an element name, a fragment, a message.
    pub detail: String,
    pub count: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChapterReport {
    pub id: ChapterId,
    pub path: String,
    pub title: Option<String>,
    /// UTF-16 length of the main flow's text.
    pub text_length: u32,
    /// UTF-16 length of the texts of the detached notes together.
    pub notes_length: u32,
    pub block_count: usize,
    pub note_count: usize,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ImportReport {
    pub chapters: Vec<ChapterReport>,
    /// Equal issues of one file are one, with a count.
    pub issues: Vec<ImportIssue>,
}

impl ImportReport {
    pub fn of(&self, severity: Severity) -> impl Iterator<Item = &ImportIssue> {
        self.issues.iter().filter(move |issue| issue.severity == severity)
    }

    pub(crate) fn add(&mut self, severity: Severity, kind: IssueKind, path: Option<&str>, detail: impl Into<String>) {
        self.add_many(severity, kind, path, detail, 1);
    }

    pub(crate) fn add_many(
        &mut self,
        severity: Severity,
        kind: IssueKind,
        path: Option<&str>,
        detail: impl Into<String>,
        count: usize,
    ) {
        let detail = detail.into();
        let same = |issue: &&mut ImportIssue| {
            issue.severity == severity && issue.kind == kind && issue.path.as_deref() == path && issue.detail == detail
        };
        match self.issues.iter_mut().find(same) {
            Some(issue) => issue.count += count,
            None => {
                self.issues.push(ImportIssue { severity, kind, path: path.map(Into::into), detail, count });
            }
        }
    }
}
