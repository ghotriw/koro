//! The package document, the contents and what is encrypted.

use std::collections::{BTreeMap, BTreeSet, HashMap};

use super::archive::{EpubArchive, normalize, resolve};
use super::description::description;
use super::xml::{self, EPUB, Element};
use crate::book::Credit;
use crate::report::*;

const OPF: &str = "http://www.idpf.org/2007/opf";

#[derive(Clone)]
pub struct ManifestItem {
    /// Normalized path inside the archive.
    pub path: String,
    pub media_type: String,
    properties: Vec<String>,
}

pub struct SpineItem {
    pub item: ManifestItem,
    pub linear: bool,
}

/// An item of the contents before its target is looked up in the chapters.
pub struct RawContentsItem {
    pub label: String,
    pub path: Option<String>,
    pub fragment: Option<String>,
    pub children: Vec<RawContentsItem>,
}

pub struct Package {
    pub path: String,
    pub title: Option<String>,
    pub credits: Vec<Credit>,
    pub language: Option<String>,
    pub description: Option<String>,
    pub manifest: BTreeMap<String, ManifestItem>,
    pub spine: Vec<SpineItem>,
    ncx: Option<String>,
    pub cover: Option<ManifestItem>,
}

impl Package {
    pub fn read(archive: &mut EpubArchive, report: &mut ImportReport) -> Result<Self, ImportError> {
        let depth = archive.limits.xml_depth;
        let container_path = "META-INF/container.xml";
        let container = xml::parse(&archive.read(container_path)?, container_path, depth, false)?;
        let invalid =
            |path: &str, message: &str| ImportError::InvalidPackage { path: path.into(), message: message.into() };
        let full_path = container
            .descendants("rootfile")
            .find_map(|rootfile| rootfile.attribute("full-path"))
            .ok_or_else(|| invalid(container_path, "no rootfile with a full-path"))?;
        let path = normalize(full_path)
            .filter(|path| !path.is_empty())
            .ok_or_else(|| ImportError::UnsafePath(full_path.into()))?;
        let package = xml::parse(&archive.read(&path)?, &path, depth, false)?;
        if package.name != "package" {
            return Err(invalid(&path, &format!("the root element is {}, not package", package.name)));
        }

        let mut manifest = BTreeMap::new();
        for element in package.first_child("manifest").into_iter().flat_map(|m| m.children_named("item")) {
            let (Some(id), Some(href)) = (element.attribute("id"), element.attribute("href")) else { continue };
            let item = ManifestItem {
                path: resolve(href, &path).path.ok_or_else(|| ImportError::UnsafePath(href.into()))?,
                media_type: element.attribute("media-type").unwrap_or_default().into(),
                properties: element
                    .attribute("properties")
                    .unwrap_or_default()
                    .split_whitespace()
                    .map(Into::into)
                    .collect(),
            };
            if manifest.contains_key(id) {
                let message = format!("the manifest repeats the id {id}; the first item is used");
                report.add(Severity::Warning, IssueKind::Spine, Some(&path), message);
            } else {
                manifest.insert(id.to_owned(), item);
            }
        }

        let spine_element = package.first_child("spine");
        let mut spine = vec![];
        for itemref in spine_element.into_iter().flat_map(|spine| spine.children_named("itemref")) {
            let id = itemref.attribute("idref").unwrap_or_default();
            match manifest.get(id) {
                Some(item) => {
                    let linear = !itemref.attribute("linear").is_some_and(|value| value.eq_ignore_ascii_case("no"));
                    spine.push(SpineItem { item: item.clone(), linear });
                }
                None => {
                    let message = format!("an itemref names no manifest item: {id}");
                    report.add(Severity::Warning, IssueKind::Spine, Some(&path), message);
                }
            }
        }
        if spine.is_empty() {
            return Err(invalid(&path, "the spine has no readable item"));
        }

        let metadata = package.first_child("metadata");
        let cover = manifest.values().find(|item| item.properties.iter().any(|p| p == "cover-image")).or_else(|| {
            let meta = metadata?.children_named("meta").find(|meta| meta.attribute("name") == Some("cover"))?;
            manifest.get(meta.attribute("content")?).filter(|item| item.media_type.starts_with("image/"))
        });
        let (title, credits, language) = metadata.map(read_metadata).unwrap_or_default();
        Ok(Self {
            title,
            credits,
            language,
            description: metadata.and_then(|m| m.children_named("description").find_map(description)),
            cover: cover.cloned(),
            ncx: spine_element.and_then(|spine| spine.attribute("toc")).map(Into::into),
            path,
            manifest,
            spine,
        })
    }

    /// The navigation document of EPUB 3, or the NCX when the first is missing or damaged. Contents only help to find a
    /// place, and the spine has every chapter: a damaged file is reported and does not stop the import.
    pub fn read_contents(&self, archive: &mut EpubArchive, report: &mut ImportReport) -> Vec<RawContentsItem> {
        type Parse = fn(&Element, &str) -> Vec<RawContentsItem>;
        let nav = self.manifest.values().find(|item| item.properties.iter().any(|p| p == "nav"));
        let ncx = self.ncx.as_ref().and_then(|id| self.manifest.get(id));
        let ncx = ncx.or_else(|| self.manifest.values().find(|item| item.media_type == "application/x-dtbncx+xml"));
        for (item, parse) in [(nav, parse_nav as Parse), (ncx, parse_ncx)] {
            let Some(ManifestItem { path, .. }) = item else { continue };
            let depth = archive.limits.xml_depth;
            let root = archive.read(path).and_then(|data| xml::parse(&data, path, depth, true));
            let message = match root.map(|root| parse(&root, path)) {
                Ok(items) if items.is_empty() => continue,
                Ok(items) => match damaged_target(&items) {
                    None => return items,
                    Some(target) => format!(
                        "the contents are damaged: {DAMAGED} or more different items lead to the start of {target}"
                    ),
                },
                Err(error) => format!("the contents cannot be read: {error}"),
            };
            report.add(Severity::Warning, IssueKind::Contents, Some(path), message);
        }
        vec![]
    }
}

fn read_metadata(metadata: &Element) -> (Option<String>, Vec<Credit>, Option<String>) {
    let refinement = |element: &Element, property: &str| {
        let id = format!("#{}", element.attribute("id")?);
        let mut metas = metadata.children_named("meta");
        let meta = metas.find(|m| m.attribute("refines") == Some(&id) && m.attribute("property") == Some(property))?;
        Some(meta.label())
    };
    let titles = || metadata.children_named("title").filter(|title| !title.label().is_empty());
    let main = titles().find(|title| refinement(title, "title-type").as_deref() == Some("main"));
    let title = main.or_else(|| titles().next()).map(Element::label);

    let mut credits = vec![];
    for (tag, fallback) in [("creator", "author"), ("contributor", "contributor"), ("publisher", "publisher")] {
        for element in metadata.children_named(tag) {
            let name = element.label();
            if name.is_empty() {
                continue;
            }
            let code = refinement(element, "role").or_else(|| element.attribute_in(OPF, "role").map(Into::into));
            credits.push(Credit { name, role: code.map_or(fallback.into(), role) });
        }
    }
    let language = metadata.children_named("language").map(Element::label).find(|language| !language.is_empty());
    (title, credits, language)
}

fn role(code: String) -> String {
    match code.to_lowercase().as_str() {
        "aut" => "author",
        "edt" => "editor",
        "trl" => "translator",
        "ill" => "illustrator",
        "nrt" => "narrator",
        "pbl" => "publisher",
        "ctb" => "contributor",
        _ => return code,
    }
    .into()
}

/// Contents are damaged when this many items with different labels lead to the start of one file. Two are common: "Part
/// One" and "Chapter One" can share a start.
const DAMAGED: usize = 3;

fn damaged_target(items: &[RawContentsItem]) -> Option<&str> {
    fn walk<'a>(items: &'a [RawContentsItem], labels: &mut HashMap<&'a str, BTreeSet<&'a str>>) -> Option<&'a str> {
        for item in items {
            if let Some(path) = &item.path
                && item.fragment.as_deref().unwrap_or_default().is_empty()
                && !item.label.is_empty()
            {
                let labels = labels.entry(path).or_default();
                labels.insert(&item.label);
                if labels.len() >= DAMAGED {
                    return Some(path);
                }
            }
            if let Some(found) = walk(&item.children, labels) {
                return Some(found);
            }
        }
        None
    }
    walk(items, &mut HashMap::new())
}

fn contents_item(
    label: Option<String>,
    href: Option<&str>,
    file: &str,
    children: Vec<RawContentsItem>,
) -> RawContentsItem {
    let (path, fragment) = href.map(|href| resolve(href, file)).map_or((None, None), |r| (r.path, r.fragment));
    RawContentsItem { label: label.unwrap_or_default(), path, fragment, children }
}

fn parse_nav(root: &Element, path: &str) -> Vec<RawContentsItem> {
    fn list(element: &Element) -> Option<&Element> {
        element.first_child("ol").or_else(|| element.first_child("ul"))
    }
    fn items(list_element: &Element, path: &str) -> Vec<RawContentsItem> {
        let item = |li: &Element| {
            let label = li.elements().find(|element| element.name == "a" || element.name == "span");
            let href = label.filter(|label| label.name == "a").and_then(|label| label.attribute("href"));
            let children = list(li).map(|nested| items(nested, path)).unwrap_or_default();
            contents_item(label.map(Element::label), href, path, children)
        };
        list_element.children_named("li").map(item).collect()
    }
    let toc = root.descendants("nav").find(|nav| nav.has_token(EPUB, "type", &["toc"]));
    let toc = toc.or_else(|| root.descendants("nav").find(|nav| nav.attribute_in(EPUB, "type").is_none()));
    toc.and_then(list).map(|list| items(list, path)).unwrap_or_default()
}

fn parse_ncx(root: &Element, path: &str) -> Vec<RawContentsItem> {
    fn items(parent: &Element, path: &str) -> Vec<RawContentsItem> {
        let item = |point: &Element| {
            let label = point.first_child("navlabel").and_then(|label| label.first_child("text"));
            let source = point.first_child("content").and_then(|content| content.attribute("src"));
            contents_item(label.map(Element::label), source, path, items(point, path))
        };
        parent.children_named("navpoint").map(item).collect()
    }
    root.first_child("navmap").map(|map| items(map, path)).unwrap_or_default()
}

/// These algorithms change only the bytes of fonts. They never make a text unreadable.
pub const OBFUSCATION: [&str; 2] = ["http://www.idpf.org/2008/embedding", "http://ns.adobe.com/pdf/enc#RC"];

/// The paths `encryption.xml` lists, with their algorithms.
pub fn read_encryption(archive: &mut EpubArchive, report: &mut ImportReport) -> HashMap<String, String> {
    let path = "META-INF/encryption.xml";
    if !archive.contains(path) {
        return HashMap::new();
    }
    let depth = archive.limits.xml_depth;
    let root = match archive.read(path).and_then(|data| xml::parse(&data, path, depth, false)) {
        Ok(root) => root,
        Err(error) => {
            let message = format!("encryption.xml cannot be read: {error}");
            report.add(Severity::Warning, IssueKind::Encryption, Some(path), message);
            return HashMap::new();
        }
    };
    let entry = |data: &Element| {
        let target = resolve(data.descendants("cipherreference").next()?.attribute("URI")?, "").path?;
        let method = data.descendants("encryptionmethod").next().and_then(|method| method.attribute("Algorithm"));
        Some((target, method.unwrap_or("unknown").to_owned()))
    };
    root.descendants("encrypteddata").filter_map(entry).collect()
}
