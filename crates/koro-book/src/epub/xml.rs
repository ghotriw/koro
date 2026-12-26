use std::borrow::Cow;

use encoding_rs::{Encoding, UTF_8, UTF_16BE, UTF_16LE};
use roxmltree::{Document, ParsingOptions};
use unicode_normalization::UnicodeNormalization;

use super::entities::{self, EntityError};
use crate::report::ImportError;

pub const XML: &str = "http://www.w3.org/XML/1998/namespace";
pub const EPUB: &str = "http://www.idpf.org/2007/ops";
pub const XLINK: &str = "http://www.w3.org/1999/xlink";

pub enum Node {
    Element(Element),
    Text(String),
}

/// A parsed element. Elements are told apart by their local names in lowercase: `svg:image` and `html:img` do not collide.
pub struct Element {
    /// Tells the element from every other one of its document.
    pub serial: usize,
    pub name: String,
    attributes: Vec<Attribute>,
    pub children: Vec<Node>,
}

struct Attribute {
    /// Empty for none.
    namespace: String,
    name: String,
    value: String,
}

impl Element {
    /// An attribute without a namespace.
    pub fn attribute(&self, name: &str) -> Option<&str> {
        self.attribute_in("", name)
    }

    pub fn attribute_in(&self, namespace: &str, name: &str) -> Option<&str> {
        let same = |attribute: &&Attribute| attribute.name == name && attribute.namespace == namespace;
        self.attributes.iter().find(same).map(|attribute| attribute.value.as_str())
    }

    /// The `id`, in the form in which `archive::resolve` gives fragments.
    pub fn id(&self) -> Option<String> {
        self.attribute("id").filter(|id| !id.is_empty()).map(|id| id.nfc().collect())
    }

    /// Whether the attribute has one of `tokens` between its spaces.
    pub fn has_token(&self, namespace: &str, name: &str, tokens: &[&str]) -> bool {
        self.attribute_in(namespace, name).is_some_and(|value| value.split_whitespace().any(|t| tokens.contains(&t)))
    }

    pub fn elements(&self) -> impl DoubleEndedIterator<Item = &Element> {
        self.children.iter().filter_map(|child| match child {
            Node::Element(element) => Some(element),
            Node::Text(_) => None,
        })
    }

    pub fn first_child(&self, name: &str) -> Option<&Element> {
        self.children_named(name).next()
    }

    pub fn children_named(&self, name: &str) -> impl Iterator<Item = &Element> {
        self.elements().filter(move |element| element.name == name)
    }

    /// Everything below with this name, in document order.
    pub fn descendants(&self, name: &str) -> impl Iterator<Item = &Element> {
        let mut waiting: Vec<_> = self.elements().rev().collect();
        std::iter::from_fn(move || {
            let next = waiting.pop()?;
            waiting.extend(next.elements().rev());
            Some(next)
        })
        .filter(move |element| element.name == name)
    }

    /// All text below as a label.
    pub fn label(&self) -> String {
        fn collect(element: &Element, result: &mut String) {
            for child in &element.children {
                match child {
                    Node::Text(text) => result.push_str(text),
                    Node::Element(element) => collect(element, result),
                }
            }
        }
        let mut raw = String::new();
        collect(self, &mut raw);
        collapse_whitespace(&without_soft_hyphens(&raw))
    }
}

/// A soft hyphen is a hint for hyphenation, not text: it splits words for search and speech.
pub fn without_soft_hyphens(text: &str) -> Cow<'_, str> {
    if text.contains('\u{AD}') { text.replace('\u{AD}', "").into() } else { text.into() }
}

/// HTML white space: a run of ASCII white space becomes one space, the ends are trimmed. A no-break space stays.
pub fn collapse_whitespace(text: &str) -> String {
    text.split_ascii_whitespace().collect::<Vec<_>>().join(" ")
}

/// Parses a document. With `xhtml`, it can use the named characters of XHTML.
pub fn parse(data: &[u8], path: &str, max_depth: usize, xhtml: bool) -> Result<Element, ImportError> {
    let failure = |(line, column): (u32, u32), message: String| ImportError::UnparsableXml {
        path: path.into(),
        line,
        column,
        message,
    };
    let source = decode(data).map_err(|message| failure((1, 1), message))?;
    let source = if xhtml {
        entities::expand(&source).map_err(|error| match error {
            EntityError::Declared => failure((1, 1), "the DOCTYPE declares entities of its own".into()),
            EntityError::Unknown { name, offset } => {
                failure(position(&source, offset), format!("unknown entity &{name};"))
            }
        })?
    } else {
        Cow::Borrowed(&*source)
    };
    let options = ParsingOptions { allow_dtd: true, ..ParsingOptions::default() };
    let document = Document::parse_with_options(&source, options).map_err(|error| {
        let at = error.pos();
        failure((at.row, at.col), error.to_string())
    })?;
    let mut serial = 0;
    build(document.root_element(), max_depth, &mut serial).map_err(|offset| {
        failure(position(&source, offset), format!("the document nests deeper than {max_depth} elements"))
    })
}

fn position(source: &str, offset: usize) -> (u32, u32) {
    let before = &source[..offset];
    let line = before.matches('\n').count() + 1;
    let column = before.rsplit('\n').next().unwrap_or_default().chars().count() + 1;
    (line as u32, column as u32)
}

/// Fails with the offset of an element that lies too deep.
fn build(node: roxmltree::Node, depth: usize, serial: &mut usize) -> Result<Element, usize> {
    if depth == 0 {
        return Err(node.range().start);
    }
    let attributes = node.attributes().map(|attribute| Attribute {
        namespace: attribute.namespace().unwrap_or_default().into(),
        name: attribute.name().into(),
        value: attribute.value().into(),
    });
    *serial += 1;
    let mut element = Element {
        serial: *serial,
        name: node.tag_name().name().to_lowercase(),
        attributes: attributes.collect(),
        children: vec![],
    };
    for child in node.children() {
        if child.is_element() {
            element.children.push(Node::Element(build(child, depth - 1, serial)?));
        } else if let Some(text) = child.text().filter(|_| child.is_text()) {
            // A comment between two texts does not part them.
            match element.children.last_mut() {
                Some(Node::Text(last)) => last.push_str(text),
                _ => element.children.push(Node::Text(text.into())),
            }
        }
    }
    Ok(element)
}

/// The text of the file: by its byte order mark, by its first bytes, or by the encoding it declares.
fn decode(data: &[u8]) -> Result<Cow<'_, str>, String> {
    let (encoding, data) = match (Encoding::for_bom(data), data) {
        (Some((encoding, length)), _) => (encoding, &data[length..]),
        (None, [0, _, ..]) => (UTF_16BE, data),
        (None, [_, 0, ..]) => (UTF_16LE, data),
        _ => (declared_encoding(data)?, data),
    };
    if encoding == UTF_8 {
        return std::str::from_utf8(data).map(Cow::Borrowed).map_err(|error| error.to_string());
    }
    encoding
        .decode_without_bom_handling_and_without_replacement(data)
        .ok_or_else(|| format!("the text is not valid {}", encoding.name()))
}

fn declared_encoding(data: &[u8]) -> Result<&'static Encoding, String> {
    let head = String::from_utf8_lossy(&data[..data.len().min(256)]);
    let declaration =
        head.strip_prefix("<?xml").and_then(|rest| rest.split_once("?>")).map_or("", |(inside, _)| inside);
    let Some((_, value)) = declaration.split_once("encoding") else { return Ok(UTF_8) };
    let label = value.split(['"', '\'']).nth(1).unwrap_or_default();
    match Encoding::for_label(label.as_bytes()) {
        // The first bytes have shown that it is no UTF-16.
        Some(encoding) if encoding == UTF_16LE || encoding == UTF_16BE => Ok(UTF_8),
        Some(encoding) => Ok(encoding),
        None => Err(format!("unknown encoding \"{label}\"")),
    }
}
