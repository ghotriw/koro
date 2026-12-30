//! Import of an EPUB file.

mod archive;
mod converter;
mod description;
mod entities;
mod links;
mod package;
mod resources;
mod split;
mod xml;

use std::collections::{HashMap, HashSet};
use std::ops::ControlFlow;
use std::path::Path;

use unicode_segmentation::UnicodeSegmentation;

pub use archive::{BookArchive, hash_of_file};
pub(crate) use converter::{append_run, is_known_scheme, scheme};
#[cfg(test)]
pub(crate) use {archive::EpubArchive, converter::is_hidden, xml::Element, xml::Node, xml::parse as parse_xml};

#[cfg(not(test))]
use archive::EpubArchive;
use converter::{Book, ConvertedChapter, Place, convert};
use links::{LinkResolver, Resolved};
use package::{Package, RawContentsItem};
use resources::{ResourceStore, extension};
use split::MAX_COPIES;

use crate::book::*;
use crate::document::*;
use crate::report::*;
use crate::stack::on_deep_thread;

/// Raised when the conversion changes. It never makes a book unreadable.
pub const IMPORTER_VERSION: u32 = 1;

#[derive(Debug, Clone, Default)]
pub struct ImportOptions {
    /// The name the user knows the file by, when the path is that of a copy. Without its extension it is the title of a
    /// book that has none.
    pub file_name: Option<String>,
    pub limits: ImportLimits,
}

pub struct ImportedBook {
    pub book: BookDocument,
    pub report: ImportReport,
    /// The source archive, open: the book's resources are still in it.
    pub archive: BookArchive,
}

/// Converts the book. Before each chapter `progress` gets the share of those converted, 0 to 1, and says whether to go
/// on; if not, the error is `Cancelled`.
pub fn import_epub(
    path: &Path,
    options: ImportOptions,
    progress: &mut dyn FnMut(f64) -> ControlFlow<()>,
) -> Result<ImportedBook, ImportError> {
    on_deep_thread(|progress| import(path, options, progress), progress)?
}

fn import(
    file: &Path,
    options: ImportOptions,
    progress: &mut dyn FnMut(f64) -> ControlFlow<()>,
) -> Result<ImportedBook, ImportError> {
    let mut report = ImportReport::default();
    let mut archive = EpubArchive::open(file, options.limits)?;
    let encryption = package::read_encryption(&mut archive, &mut report);
    let package = Package::read(&mut archive, &mut report)?;

    let (obfuscated, encrypted): (Vec<_>, Vec<_>) =
        encryption.into_iter().partition(|(_, algorithm)| package::OBFUSCATION.contains(&algorithm.as_str()));
    if !obfuscated.is_empty() {
        let (severity, kind) = (Severity::Note, IssueKind::Encryption);
        report.add_many(severity, kind, None, "obfuscated fonts ignored", obfuscated.len());
    }
    let encrypted: HashSet<String> = encrypted.into_iter().map(|(path, _)| path).collect();

    // The reading order. A document named twice is read once.
    let mut chapter_ids = HashMap::new();
    let mut spine = vec![];
    for item in &package.spine {
        let path = &item.item.path;
        if chapter_ids.contains_key(path) {
            let message = format!("{path} is in the spine twice; kept once");
            report.add(Severity::Warning, IssueKind::Spine, Some(&package.path), message);
        } else {
            chapter_ids.insert(path.clone(), format!("c{}", spine.len() + 1));
            spine.push(item);
        }
    }
    let media_types = package.manifest.values().rev().map(|item| (item.path.clone(), item.media_type.clone()));
    // Whether an encrypted document of the reading order can be read is found out by parsing it. An image cannot tell.
    let documents: HashSet<&String> = spine
        .iter()
        .map(|item| &item.item)
        .filter(|item| !is_picture(&item.media_type))
        .map(|item| &item.path)
        .collect();
    let unreadable = encrypted.iter().filter(|path| !documents.contains(path)).cloned();
    let mut resources = ResourceStore::new(media_types.collect(), unreadable.collect());

    let mut converted = vec![];
    let mut protected = vec![];
    for (index, item) in spine.iter().enumerate() {
        if progress(index as f64 / spine.len() as f64).is_break() {
            return Err(ImportError::Cancelled);
        }
        let path = item.item.path.as_str();
        let id = chapter_ids[path].clone();
        let media_type = item.item.media_type.to_lowercase();
        let plain = |blocks| ConvertedChapter {
            id: id.clone(),
            path: path.into(),
            is_primary: item.linear,
            document: ChapterDocument::new(blocks),
            fragments: vec![],
            split_from: None,
        };
        if is_picture(&media_type) {
            let resource = resources.register(path, None, &mut archive, &mut report)?;
            converted.push(plain(vec![Content::Image(Image { resource, alt: None }).into()]));
            continue;
        }
        let is_markup = matches!(
            media_type.as_str(),
            "application/xhtml+xml" | "text/html" | "image/svg+xml" | "application/xml" | "text/xml"
        ) || matches!(extension(path).as_str(), "xhtml" | "html" | "htm" | "xml" | "svg");
        if !is_markup {
            let message = format!("the reading order holds a {media_type} file; it has no text here");
            report.add(Severity::Loss, IssueKind::Spine, Some(path), message);
            converted.push(plain(vec![]));
            continue;
        }
        let data = archive.read(path)?;
        let root = match xml::parse(&data, path, archive.limits.xml_depth, true) {
            Ok(root) => root,
            // An encrypted document that does not parse is the one case of DRM: its text cannot be read.
            Err(ImportError::UnparsableXml { .. }) if encrypted.contains(path) => {
                protected.push(path.to_owned());
                continue;
            }
            Err(error) => return Err(error),
        };
        if encrypted.contains(path) {
            let message = "listed as encrypted, but the text is readable";
            report.add(Severity::Note, IssueKind::Encryption, Some(path), message);
        }
        let book =
            Book { archive: &mut archive, resources: &mut resources, report: &mut report, chapter_ids: &chapter_ids };
        converted.push(convert(book, path, id, &root, item.linear)?);
    }
    if !protected.is_empty() {
        return Err(ImportError::DrmProtected(protected));
    }

    let raw_contents = package.read_contents(&mut archive, &mut report);
    let mut copies = MAX_COPIES;
    let split = |chapter: ConvertedChapter| chapter.split(&raw_contents, &mut copies, &mut report);
    let mut converted: Vec<_> = converted.into_iter().flat_map(split).collect();
    // Every chapter has its ID now.
    let resolver = LinkResolver::new(&converted);
    for chapter in &mut converted {
        resolver.resolve_links(chapter, &mut report);
    }
    let contents = resolve_contents(raw_contents, &chapter_ids, &resolver, &mut report);

    let mut cover = None;
    if let Some(item) = &package.cover {
        let id = resources.register(&item.path, None, &mut archive, &mut report)?;
        cover = resources.resources.iter().any(|resource| resource.id == id).then_some(id);
    }
    if package.title.is_none() {
        let message = "no title; the file name is used";
        report.add(Severity::Warning, IssueKind::Metadata, Some(&package.path), message);
    }
    let title = package.title.unwrap_or_else(|| {
        let name = options.file_name.as_deref().map_or(file, Path::new);
        name.file_stem().unwrap_or_default().to_string_lossy().into_owned()
    });

    let mut source_references = vec![];
    let mut chapters = vec![];
    for chapter in converted {
        let reference = |fragment, anchor, note| SourceReference {
            path: chapter.path.clone(),
            fragment,
            chapter: chapter.id.clone(),
            anchor,
            note,
        };
        // The path alone means the start of the document, which is in its first part.
        if chapter.split_from.is_none() {
            source_references.push(reference(None, None, None));
        }
        source_references.extend(chapter.fragments.into_iter().map(|(name, place)| match place {
            Place::Start => reference(Some(name), None, None),
            Place::Anchor(id) => reference(Some(name), Some(id), None),
            Place::Note(id) => reference(Some(name), None, Some(id)),
        }));

        let document = chapter.document;
        let title = contents_title(&chapter.id, &contents)
            .or_else(|| first_heading(&document.blocks))
            .or_else(|| bold_title(&document));
        let main = document.projection();
        let notes = document.notes.keys().filter_map(|id| document.note_projection(id).ok());
        report.chapters.push(ChapterReport {
            id: chapter.id.clone(),
            path: chapter.path,
            title: title.clone(),
            text_length: main.length(),
            notes_length: notes.map(|note| note.length()).sum(),
            block_count: main.blocks().len(),
            note_count: document.notes.len(),
        });
        chapters.push(Chapter { id: chapter.id, title, is_primary: chapter.is_primary, document });
    }

    let book = BookDocument {
        metadata: BookMetadata {
            title,
            credits: package.credits,
            language: package.language,
            description: package.description,
        },
        cover,
        contents,
        chapters,
        resources: resources.resources,
        source_references,
        source: SourceDescriptor {
            format: "epub".into(),
            file_hash: archive.file_hash.clone(),
            importer_version: IMPORTER_VERSION,
        },
    };
    Ok(ImportedBook { book, report, archive: BookArchive(archive) })
}

/// SVG is a document: it can have text.
fn is_picture(media_type: &str) -> bool {
    let media_type = media_type.to_lowercase();
    media_type.starts_with("image/") && media_type != "image/svg+xml"
}

fn resolve_contents(
    items: Vec<RawContentsItem>,
    chapter_ids: &HashMap<String, ChapterId>,
    resolver: &LinkResolver,
    report: &mut ImportReport,
) -> Vec<ContentsItem> {
    let mut resolve = |RawContentsItem { label, path, fragment, children }: RawContentsItem| {
        let mut target = None;
        if let Some(path) = path {
            if let Some(chapter) = chapter_ids.get(&path) {
                let (chapter, anchor) = match resolver.resolve(chapter, fragment.as_deref()) {
                    Resolved::Anchor(holder, id) => (holder, Some(id)),
                    Resolved::Start => (chapter.clone(), None),
                    Resolved::Note | Resolved::Missing => {
                        let message = format!("contents: {}", fragment.unwrap_or_default());
                        report.add(Severity::Warning, IssueKind::MissingAnchor, Some(&path), message);
                        (chapter.clone(), None)
                    }
                };
                target = Some(ContentsTarget { chapter, anchor });
            } else {
                let message = format!("\"{label}\" points outside the reading order");
                report.add(Severity::Loss, IssueKind::Contents, Some(&path), message);
            }
        }
        ContentsItem { label, target, children: resolve_contents(children, chapter_ids, resolver, report) }
    };
    items.into_iter().map(&mut resolve).collect()
}

/// The label of the first item that leads to the start of the chapter, or else into it.
fn contents_title(chapter: &str, items: &[ContentsItem]) -> Option<String> {
    let mut inside = None;
    let mut waiting: Vec<_> = items.iter().rev().collect();
    while let Some(item) = waiting.pop() {
        if let Some(target) = &item.target
            && target.chapter == chapter
            && !item.label.is_empty()
        {
            if target.anchor.is_none() {
                return Some(item.label.clone());
            }
            inside = inside.or(Some(&item.label));
        }
        waiting.extend(item.children.iter().rev());
    }
    inside.cloned()
}

fn first_heading(blocks: &[Block]) -> Option<String> {
    blocks.iter().find_map(|block| match &block.content {
        Content::Heading { inlines, .. } => {
            let mut text = String::new();
            for inline in inlines {
                match inline {
                    Inline::Text(run) => text.push_str(&run.text),
                    Inline::Link(link) => link.runs.iter().for_each(|run| text.push_str(&run.text)),
                    Inline::HardBreak => text.push(' '),
                    _ => {}
                }
            }
            Some(xml::collapse_whitespace(&text)).filter(|text| !text.is_empty())
        }
        Content::Quotation { blocks } => first_heading(blocks),
        Content::List(list) => list.items.iter().find_map(|item| first_heading(&item.blocks)),
        _ => None,
    })
}

/// The longest title that a bold paragraph can be, in characters as a reader counts them.
const BOLD_TITLE: usize = 60;

/// The chapter's first block when it is a short paragraph, all of it bold, that does not end like a sentence: a heading
/// the book did not mark. Nothing else is taken, so a chapter without a title does not get a line of its text.
fn bold_title(document: &ChapterDocument) -> Option<String> {
    let Content::Paragraph { inlines } = &document.blocks.first()?.content else { return None };
    let mut text = String::new();
    for inline in inlines {
        match inline {
            Inline::Text(run) if run.marks.strong || run.text.trim().is_empty() => text.push_str(&run.text),
            Inline::Anchor(_) => {}
            _ => return None,
        }
    }
    let title = text.split_whitespace().collect::<Vec<_>>().join(" ");
    // A quote or bracket at the end, with spaces before it (« Non ! »), does not hide the end of a sentence.
    let last = title.chars().rev().find(|c| !"\"'”’»)]}".contains(*c) && !c.is_whitespace())?;
    (title.graphemes(true).count() <= BOLD_TITLE && !".?!…".contains(last)).then_some(title)
}
