//! The JSON of a chapter document: compact, keys sorted, text outside ASCII as it is, fields without a value left out.
//! Equal documents give equal bytes.

use std::collections::BTreeMap;

use serde::de::Error as _;
use serde::ser::{SerializeMap, SerializeStruct};
use serde::{Deserialize, Deserializer, Serialize, Serializer};

use crate::document::*;
use crate::stack::with_stack;

/// The schema this code reads and writes. A document of another version is never reinterpreted.
pub const SCHEMA_VERSION: i64 = 1;

/// Brackets inside brackets. A quotation or a list takes two for each element of a source, whose depth the import
/// limits; a document that nests deeper does not come from here.
const MAX_NESTING: usize = 1_100;

#[derive(Debug, thiserror::Error)]
pub enum DocumentError {
    #[error("the chapter document uses schema version {0}; this build reads version {SCHEMA_VERSION}")]
    UnsupportedVersion(i64),
    #[error("the chapter document cannot be read: {0}")]
    Malformed(#[from] serde_json::Error),
}

impl ChapterDocument {
    pub fn to_json(&self) -> Vec<u8> {
        // Only a writer that fails or a key that is no string could make this fail.
        with_stack(|| serde_json::to_vec(self)).expect("a document is always JSON")
    }

    pub fn from_json(json: &[u8]) -> Result<Self, DocumentError> {
        if nesting(json) > MAX_NESTING {
            return Err(serde_json::Error::custom("nested too deeply").into());
        }
        #[derive(Deserialize)]
        struct Header {
            version: i64,
        }
        with_stack(|| {
            let error = match unlimited::<Versioned>(json) {
                Ok(Versioned { version: SCHEMA_VERSION, document }) => return Ok(document),
                Ok(Versioned { version, .. }) => return Err(DocumentError::UnsupportedVersion(version)),
                Err(error) => error,
            };
            // A document of another version says so, and not that a field is wrong.
            match unlimited::<Header>(json) {
                Ok(Header { version }) if version != SCHEMA_VERSION => Err(DocumentError::UnsupportedVersion(version)),
                _ => Err(error.into()),
            }
        })
    }
}

/// Without the limit of 128 levels in serde_json, which a book can exceed.
fn unlimited<'a, T: Deserialize<'a>>(json: &'a [u8]) -> Result<T, serde_json::Error> {
    let mut deserializer = serde_json::Deserializer::from_slice(json);
    deserializer.disable_recursion_limit();
    let value = T::deserialize(&mut deserializer)?;
    deserializer.end()?;
    Ok(value)
}

fn nesting(json: &[u8]) -> usize {
    let (mut depth, mut deepest) = (0usize, 0);
    let (mut quoted, mut escaped) = (false, false);
    for byte in json {
        match byte {
            _ if escaped => escaped = false,
            b'\\' if quoted => escaped = true,
            b'"' => quoted = !quoted,
            b'[' | b'{' if !quoted => {
                depth += 1;
                deepest = deepest.max(depth);
            }
            b']' | b'}' if !quoted => depth = depth.saturating_sub(1),
            _ => {}
        }
    }
    deepest
}

// Writing. The fields come in the order of their names.

impl Serialize for ChapterDocument {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(None)?;
        map.serialize_entry("blocks", &self.blocks)?;
        optional(&mut map, "language", &self.language)?;
        map.serialize_entry("notes", &self.notes)?;
        map.serialize_entry("version", &SCHEMA_VERSION)?;
        map.end()
    }
}

fn optional<M: SerializeMap>(map: &mut M, key: &str, value: &Option<impl Serialize>) -> Result<(), M::Error> {
    value.as_ref().map_or(Ok(()), |value| map.serialize_entry(key, value))
}

impl Serialize for Block {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(None)?;
        if let Content::Image(image) = &self.content {
            optional(&mut map, "alt", &image.alt)?;
        }
        optional(&mut map, "anchor", &self.anchor)?;
        match &self.content {
            Content::Heading { level, inlines } => {
                map.serialize_entry("inlines", inlines)?;
                map.serialize_entry("kind", "heading")?;
                optional(&mut map, "language", &self.language)?;
                map.serialize_entry("level", level)?;
            }
            Content::Paragraph { inlines } => {
                map.serialize_entry("inlines", inlines)?;
                map.serialize_entry("kind", "paragraph")?;
                optional(&mut map, "language", &self.language)?;
            }
            Content::Quotation { blocks } => {
                map.serialize_entry("blocks", blocks)?;
                map.serialize_entry("kind", "quotation")?;
                optional(&mut map, "language", &self.language)?;
            }
            Content::List(list) => {
                map.serialize_entry("items", &list.items)?;
                map.serialize_entry("kind", "list")?;
                optional(&mut map, "language", &self.language)?;
                map.serialize_entry("ordered", &list.ordered)?;
                optional(&mut map, "start", &list.start)?;
                if list.style != ListStyle::Decimal {
                    map.serialize_entry("style", &list.style)?;
                }
            }
            Content::Image(image) => {
                map.serialize_entry("kind", "image")?;
                optional(&mut map, "language", &self.language)?;
                map.serialize_entry("resource", &image.resource)?;
            }
            Content::SceneBreak => {
                map.serialize_entry("kind", "sceneBreak")?;
                optional(&mut map, "language", &self.language)?;
            }
        }
        map.end()
    }
}

impl Serialize for ListItem {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(None)?;
        optional(&mut map, "anchor", &self.anchor)?;
        map.serialize_entry("blocks", &self.blocks)?;
        optional(&mut map, "language", &self.language)?;
        map.end()
    }
}

impl Serialize for TextRun {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(None)?;
        optional(&mut map, "language", &self.language)?;
        if self.marks != Marks::default() {
            let names = [(self.marks.emphasis, "emphasis"), (self.marks.strong, "strong")];
            let names: Vec<_> = names.into_iter().filter(|(set, _)| *set).map(|(_, name)| name).collect();
            map.serialize_entry("marks", &names)?;
        }
        map.serialize_entry("text", &self.text)?;
        map.end()
    }
}

impl Serialize for Inline {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = match self {
            Self::Text(run) => return run.serialize(serializer),
            _ => serializer.serialize_map(None)?,
        };
        match self {
            Self::Text(_) => {}
            Self::Link(link) => {
                map.serialize_entry("inlines", &link.runs)?;
                map.serialize_entry("kind", "link")?;
                map.serialize_entry("target", &link.target)?;
            }
            Self::NoteRef(note) => {
                map.serialize_entry("kind", "noteRef")?;
                map.serialize_entry("label", &note.label)?;
                map.serialize_entry("target", &note.target)?;
            }
            Self::HardBreak => map.serialize_entry("kind", "hardBreak")?,
            Self::Anchor(id) => {
                map.serialize_entry("id", id)?;
                map.serialize_entry("kind", "anchor")?;
            }
        }
        map.end()
    }
}

impl Serialize for LinkTarget {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(None)?;
        match self {
            Self::External { url } => map.serialize_entry("url", url)?,
            Self::Anchor(anchor) => map.serialize_entry("anchor", anchor)?,
            Self::Entry { entry, anchor } => {
                optional(&mut map, "anchor", anchor)?;
                map.serialize_entry("entry", entry)?;
            }
        }
        map.end()
    }
}

/// A local target is a plain string, a qualified one an object.
impl Serialize for NoteTarget {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::Local(id) => serializer.serialize_str(id),
            Self::Qualified { entry, anchor } => {
                let mut target = serializer.serialize_struct("target", 2)?;
                target.serialize_field("anchor", anchor)?;
                target.serialize_field("entry", entry)?;
                target.end()
            }
        }
    }
}

// Reading: the fields of every kind together, then what the kind needs.

struct Versioned {
    version: i64,
    document: ChapterDocument,
}

impl<'de> Deserialize<'de> for Versioned {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Wire {
            version: i64,
            language: Option<String>,
            blocks: Vec<Block>,
            notes: Option<BTreeMap<String, Vec<Block>>>,
        }
        let Wire { version, language, blocks, notes } = Wire::deserialize(deserializer)?;
        Ok(Self { version, document: ChapterDocument { language, blocks, notes: notes.unwrap_or_default() } })
    }
}

fn need<T, E: serde::de::Error>(value: Option<T>, field: &'static str) -> Result<T, E> {
    value.ok_or_else(|| E::missing_field(field))
}

impl<'de> Deserialize<'de> for Block {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Wire {
            kind: String,
            anchor: Option<String>,
            language: Option<String>,
            level: Option<u8>,
            inlines: Option<Vec<Inline>>,
            blocks: Option<Vec<Block>>,
            ordered: Option<bool>,
            start: Option<i64>,
            style: Option<ListStyle>,
            items: Option<Vec<ListItem>>,
            resource: Option<String>,
            alt: Option<String>,
        }
        let wire = Wire::deserialize(deserializer)?;
        let content = match wire.kind.as_str() {
            "heading" => {
                let level = need(wire.level, "level")?;
                if !(1..=6).contains(&level) {
                    return Err(D::Error::custom(format!("heading level {level} is not 1 through 6")));
                }
                Content::Heading { level, inlines: need(wire.inlines, "inlines")? }
            }
            "paragraph" => Content::Paragraph { inlines: need(wire.inlines, "inlines")? },
            "quotation" => Content::Quotation { blocks: need(wire.blocks, "blocks")? },
            "list" => Content::List(List {
                ordered: need(wire.ordered, "ordered")?,
                start: wire.start,
                style: wire.style.unwrap_or_default(),
                items: need(wire.items, "items")?,
            }),
            "image" => Content::Image(Image { resource: need(wire.resource, "resource")?, alt: wire.alt }),
            "sceneBreak" => Content::SceneBreak,
            kind => return Err(D::Error::custom(format!("unknown block kind \"{kind}\""))),
        };
        Ok(Self { anchor: wire.anchor, language: wire.language, content })
    }
}

impl<'de> Deserialize<'de> for ListItem {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Wire {
            anchor: Option<String>,
            language: Option<String>,
            blocks: Vec<Block>,
        }
        let Wire { anchor, language, blocks } = Wire::deserialize(deserializer)?;
        Ok(Self { anchor, language, blocks })
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
enum Mark {
    Emphasis,
    Strong,
}

fn marks(names: Option<Vec<Mark>>) -> Marks {
    let mut marks = Marks::default();
    for name in names.unwrap_or_default() {
        match name {
            Mark::Emphasis => marks.emphasis = true,
            Mark::Strong => marks.strong = true,
        }
    }
    marks
}

impl<'de> Deserialize<'de> for TextRun {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Wire {
            text: String,
            language: Option<String>,
            marks: Option<Vec<Mark>>,
        }
        let wire = Wire::deserialize(deserializer)?;
        Ok(Self { text: wire.text, language: wire.language, marks: marks(wire.marks) })
    }
}

#[derive(Deserialize)]
#[serde(untagged)]
enum WireTarget {
    Local(String),
    Place { url: Option<String>, entry: Option<String>, anchor: Option<String> },
}

impl<'de> Deserialize<'de> for Inline {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Wire {
            kind: Option<String>,
            text: Option<String>,
            language: Option<String>,
            marks: Option<Vec<Mark>>,
            label: Option<String>,
            target: Option<WireTarget>,
            inlines: Option<Vec<TextRun>>,
            id: Option<String>,
        }
        let wire = Wire::deserialize(deserializer)?;
        let Some(kind) = wire.kind else {
            let text = need(wire.text, "text")?;
            return Ok(Self::Text(TextRun { text, language: wire.language, marks: marks(wire.marks) }));
        };
        Ok(match kind.as_str() {
            "link" => {
                let target = match need(wire.target, "target")? {
                    WireTarget::Place { url: Some(url), .. } => LinkTarget::External { url },
                    WireTarget::Place { entry: Some(entry), anchor, .. } => LinkTarget::Entry { entry, anchor },
                    WireTarget::Place { anchor: Some(anchor), .. } => LinkTarget::Anchor(anchor),
                    _ => return Err(D::Error::custom("the target of a link names no place")),
                };
                Self::Link(Link { target, runs: need(wire.inlines, "inlines")? })
            }
            "noteRef" => {
                let target = match need(wire.target, "target")? {
                    WireTarget::Local(id) => NoteTarget::Local(id),
                    WireTarget::Place { entry: Some(entry), anchor: Some(anchor), .. } => {
                        NoteTarget::Qualified { entry, anchor }
                    }
                    WireTarget::Place { .. } => {
                        return Err(D::Error::custom("the target of a note reference needs an entry and an anchor"));
                    }
                };
                Self::NoteRef(NoteRef { label: need(wire.label, "label")?, target })
            }
            "hardBreak" => Self::HardBreak,
            "anchor" => Self::Anchor(need(wire.id, "id")?),
            kind => return Err(D::Error::custom(format!("unknown inline kind \"{kind}\""))),
        })
    }
}
