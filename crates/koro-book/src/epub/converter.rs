//! One XHTML document becomes a chapter.

use std::collections::{BTreeMap, HashMap};
use std::mem::take;
use std::rc::Rc;

use super::archive::{EpubArchive, resolve};
use super::resources::ResourceStore;
use super::xml::{EPUB, Element, Node, XLINK, XML, collapse_whitespace, without_soft_hyphens};
use crate::book::ChapterId;
use crate::document::*;
use crate::projection::utf16_length;
use crate::report::*;

/// Where a source fragment ended up.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Place {
    /// The start of the chapter: ids of `html` and `body`, and ids with nothing after them.
    Start,
    Anchor(AnchorId),
    Note(String),
}

/// One spine document, or a part of one after `split`. Links to other places of the book are provisional: they hold the
/// source fragment in place of an anchor, until `LinkResolver` replaces it.
#[derive(Clone)]
pub struct ConvertedChapter {
    pub id: ChapterId,
    pub path: String,
    pub is_primary: bool,
    pub document: ChapterDocument,
    /// Source fragments in document order.
    pub fragments: Vec<(String, Place)>,
    /// For a later part of a split document, the ID by which provisional links name it: that of its first part.
    pub split_from: Option<ChapterId>,
}

/// What the conversion of one document shares with that of the others.
pub struct Book<'a> {
    pub archive: &'a mut EpubArchive,
    pub resources: &'a mut ResourceStore,
    pub report: &'a mut ImportReport,
    /// Spine paths to chapter IDs.
    pub chapter_ids: &'a HashMap<String, ChapterId>,
}

pub fn convert(
    book: Book,
    path: &str,
    id: ChapterId,
    root: &Element,
    is_primary: bool,
) -> Result<ConvertedChapter, ImportError> {
    let body = root.first_child("body");
    let language = body.and_then(language).or_else(|| language(root));
    let mut converter = Converter {
        book,
        path,
        note_ids: HashMap::new(),
        detached: HashMap::new(),
        notes: BTreeMap::new(),
        places: HashMap::new(),
        fragments: vec![],
        anchors: 0,
        links: 0,
        language: language.clone(),
    };
    converter.find_notes(root);

    for id in [Some(root), body].into_iter().flatten().filter_map(Element::id) {
        converter.register(id, Place::Start);
    }
    let context = Context {
        language: language.clone(),
        block_language: language.clone(),
        tree_language: language.clone(),
        ..Context::default()
    };
    let mut scope = Scope::default();
    let hidden = [Some(root), body].into_iter().flatten().find(|element| is_hidden(element));
    match root.name.as_str() {
        _ if let Some(element) = hidden => {
            converter.skip_hidden(element);
            collect_ids(body.unwrap_or(root), &mut scope.pending);
        }
        "svg" => converter.visit(root, &context, &mut scope, false)?,
        "html" => converter.visit_children(body.unwrap_or(root), &context, &mut scope)?,
        _ => converter.visit_children(root, &context, &mut scope)?,
    }
    let blocks = converter.close(scope);
    let fragments = converter.fragments.into_iter().map(|name| {
        let place = converter.places.remove(&name).unwrap_or(Place::Start);
        (name, place)
    });
    Ok(ConvertedChapter {
        id,
        path: path.into(),
        is_primary,
        fragments: fragments.collect(),
        document: ChapterDocument { language: language.as_deref().map(Into::into), blocks, notes: converter.notes },
        split_from: None,
    })
}

type Language = Option<Rc<str>>;

#[derive(Clone, Default)]
struct Context {
    /// In effect in the source.
    language: Language,
    /// Of the nearest text block or container the text belongs to.
    block_language: Language,
    /// What a node inherits here from the document tree without saying it.
    tree_language: Language,
    marks: Marks,
    link: Option<Rc<LinkInfo>>,
    preformatted: bool,
    /// The level, when the text is a heading.
    heading: Option<u8>,
}

struct LinkInfo {
    serial: usize,
    target: LinkTarget,
}

/// Collects blocks, with the fragments that wait for the next block and the text block being made.
#[derive(Default)]
struct Scope {
    blocks: Vec<Block>,
    pending: Vec<String>,
    text: Option<TextBlock>,
    /// An image is a block here, but in the source the line it stands in goes on until a break.
    in_line_of_image: bool,
}

struct TextBlock {
    heading: Option<u8>,
    language: Language,
    tree_language: Language,
    pieces: Vec<Piece>,
}

#[derive(Clone)]
struct TextPiece {
    text: String,
    marks: Marks,
    language: Language,
    link: Option<Rc<LinkInfo>>,
    preformatted: bool,
}

enum Piece {
    Text(TextPiece),
    Anchor(String),
    NoteRef(NoteRef),
    HardBreak,
}

struct Converter<'a> {
    book: Book<'a>,
    path: &'a str,
    /// IDs of detached notes by the fragment of their element, and by its serial number.
    note_ids: HashMap<String, String>,
    detached: HashMap<usize, String>,
    notes: BTreeMap<String, Vec<Block>>,
    places: HashMap<String, Place>,
    /// The keys of `places` in document order.
    fragments: Vec<String>,
    anchors: usize,
    links: usize,
    language: Language,
}

/// Elements without content that a reader sees.
fn is_skipped(name: &str) -> bool {
    matches!(name, "head" | "script" | "style" | "template" | "title" | "desc" | "meta" | "link" | "base")
}

fn is_container(name: &str) -> bool {
    matches!(
        name,
        "html"
            | "body"
            | "div"
            | "section"
            | "article"
            | "aside"
            | "nav"
            | "header"
            | "footer"
            | "main"
            | "figure"
            | "figcaption"
            | "details"
            | "summary"
            | "address"
            | "form"
            | "fieldset"
            | "legend"
            | "center"
            | "hgroup"
            | "dd"
            | "dt"
            | "dl"
            | "li"
            | "td"
            | "th"
            | "caption"
            | "tr"
            | "thead"
            | "tbody"
            | "tfoot"
            | "colgroup"
            | "table"
            | "optgroup"
    )
}

/// Inline elements whose formatting a document does not keep. The text stays.
fn is_dropped_formatting(name: &str) -> bool {
    matches!(name, "sup" | "sub" | "code" | "kbd" | "samp" | "tt" | "q" | "mark" | "s" | "strike" | "del" | "u")
}

/// Inline elements with nothing to keep.
fn is_transparent(name: &str) -> bool {
    matches!(
        name,
        "span"
            | "abbr"
            | "acronym"
            | "small"
            | "big"
            | "font"
            | "time"
            | "bdi"
            | "bdo"
            | "wbr"
            | "ruby"
            | "rt"
            | "rp"
            | "data"
            | "label"
            | "output"
            | "ins"
            | "nobr"
            | "picture"
            | "source"
            | "track"
            | "param"
            | "noscript"
    )
}

fn heading_level(name: &str) -> Option<u8> {
    match name.as_bytes() {
        [b'h', digit @ b'1'..=b'6'] => Some(digit - b'0'),
        _ => None,
    }
}

fn language(element: &Element) -> Language {
    let value = element.attribute_in(XML, "lang").or_else(|| element.attribute("lang"))?.trim();
    (!value.is_empty()).then(|| value.into())
}

pub(crate) fn is_hidden(element: &Element) -> bool {
    let style = || {
        let style: String = element.attribute("style")?.to_lowercase().split_whitespace().collect();
        Some(style.contains("display:none") || style.contains("visibility:hidden"))
    };
    element.attribute("hidden").is_some() || style().unwrap_or(false)
}

/// The text a reader sees below an element, which may be hidden itself.
fn visible_text(element: &Element) -> String {
    fn collect(element: &Element, result: &mut String) {
        for child in &element.children {
            match child {
                Node::Text(text) => result.push_str(text),
                Node::Element(inner) if !is_skipped(&inner.name) && !is_hidden(inner) => collect(inner, result),
                Node::Element(_) => {}
            }
        }
    }
    let mut raw = String::new();
    collect(element, &mut raw);
    collapse_whitespace(&without_soft_hyphens(&raw))
}

fn is_blank(text: &str) -> bool {
    text.bytes().all(|byte| byte.is_ascii_whitespace())
}

/// The scheme of a URL, in lowercase.
pub(crate) fn scheme(href: &str) -> Option<String> {
    let (scheme, _) = href.trim().split_once(':')?;
    let valid = scheme.starts_with(|c: char| c.is_ascii_alphabetic())
        && scheme.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '-' | '.'));
    valid.then(|| scheme.to_ascii_lowercase())
}

/// Whether a link with this scheme may be opened.
pub(crate) fn is_known_scheme(scheme: &str) -> bool {
    matches!(scheme, "http" | "https" | "mailto" | "tel" | "ftp")
}

impl Context {
    /// The language a container has to say, because the tree does not imply it.
    fn own_language(&self) -> Option<String> {
        self.language.as_deref().filter(|_| self.language != self.tree_language).map(Into::into)
    }

    /// Inside a block that says the language in effect.
    fn inside_block(&self) -> Self {
        let mut context = self.clone();
        context.block_language.clone_from(&self.language);
        context.tree_language.clone_from(&self.language);
        context
    }
}

impl Converter<'_> {
    fn note(&mut self, severity: Severity, kind: IssueKind, detail: impl Into<String>) {
        self.book.report.add(severity, kind, Some(self.path), detail);
    }

    fn count(&mut self, severity: Severity, kind: IssueKind, detail: &str, count: usize) {
        self.book.report.add_many(severity, kind, Some(self.path), detail, count);
    }

    /// Finds the marked notes that the chapter references: those are detached. `aside` alone is not a mark, and a
    /// reference inside the note itself does not count.
    fn find_notes(&mut self, root: &Element) {
        #[derive(Default)]
        struct Found {
            notes: Vec<(usize, String)>,
            /// By fragment, the outermost note each reference to it is in.
            references: HashMap<String, Vec<Option<usize>>>,
        }
        fn walk(element: &Element, mut note: Option<usize>, path: &str, found: &mut Found) {
            if is_skipped(&element.name) || is_hidden(element) {
                return;
            }
            let is_note = || {
                element.has_token(EPUB, "type", &["footnote", "endnote", "rearnote"])
                    || element.has_token("", "role", &["doc-footnote", "doc-endnote"])
            };
            if note.is_none()
                && is_note()
                && let Some(id) = element.id()
            {
                found.notes.push((element.serial, id));
                note = Some(element.serial);
            }
            if element.name == "a"
                && let Some(href) = element.attribute("href")
            {
                let reference = resolve(href, path);
                if reference.path.as_deref() == Some(path)
                    && let Some(fragment) = reference.fragment.filter(|fragment| !fragment.is_empty())
                    && !visible_text(element).is_empty()
                {
                    found.references.entry(fragment).or_default().push(note);
                }
            }
            element.elements().for_each(|child| walk(child, note, path, found));
        }
        let mut found = Found::default();
        walk(root, None, self.path, &mut found);
        for (serial, id) in found.notes {
            let referenced =
                found.references.get(&id).is_some_and(|from| from.iter().any(|note| *note != Some(serial)));
            // Of two notes with one id, only the first is detached.
            if referenced && !self.note_ids.contains_key(&id) {
                let note = format!("n{}", self.note_ids.len() + 1);
                self.detached.insert(serial, note.clone());
                self.note_ids.insert(id, note);
            }
        }
    }

    // Fragments and anchors

    fn register(&mut self, fragment: String, place: Place) {
        if self.places.contains_key(&fragment) {
            self.note(Severity::Warning, IssueKind::DuplicateAnchor, fragment);
            return;
        }
        self.fragments.push(fragment.clone());
        self.places.insert(fragment, place);
    }

    /// Issues one anchor for a position that several source fragments name.
    fn issue_anchor(&mut self, names: Vec<String>) -> Option<AnchorId> {
        let (fresh, repeated): (Vec<_>, Vec<_>) = names.into_iter().partition(|name| !self.places.contains_key(name));
        for name in repeated {
            self.note(Severity::Warning, IssueKind::DuplicateAnchor, name);
        }
        if fresh.is_empty() {
            return None;
        }
        self.anchors += 1;
        let id = format!("a{}", self.anchors);
        for name in fresh {
            self.register(name, Place::Anchor(id.clone()));
        }
        Some(id)
    }

    /// Ends the scope. Fragments left over lead to its last block, or to the start.
    fn close(&mut self, mut scope: Scope) -> Vec<Block> {
        self.flush(&mut scope);
        let names = scope.pending;
        if names.is_empty() {
            return scope.blocks;
        }
        let place = match scope.blocks.last_mut() {
            Some(last) if last.anchor.is_none() => {
                last.anchor = self.issue_anchor(names);
                return scope.blocks;
            }
            Some(last) => last.anchor.clone().map_or(Place::Start, Place::Anchor),
            None => Place::Start,
        };
        for name in names {
            if !self.places.contains_key(&name) {
                self.register(name, place.clone());
            }
        }
        scope.blocks
    }

    fn emit(&mut self, content: Content, language: Option<String>, scope: &mut Scope) {
        let anchor = self.issue_anchor(take(&mut scope.pending));
        scope.blocks.push(Block { anchor, language, content });
    }

    // The walk over the source

    fn visit_children(&mut self, element: &Element, context: &Context, scope: &mut Scope) -> Result<(), ImportError> {
        for child in &element.children {
            match child {
                Node::Text(text) => self.text(text, context, scope),
                Node::Element(inner) => self.visit(inner, context, scope, false)?,
            }
        }
        Ok(())
    }

    fn text(&mut self, source: &str, context: &Context, scope: &mut Scope) {
        let text = without_soft_hyphens(source);
        let removed = (source.len() - text.len()) / '\u{AD}'.len_utf8();
        if removed > 0 {
            self.count(Severity::Note, IssueKind::SoftHyphen, "soft hyphens removed", removed);
        }
        // White space between blocks starts nothing.
        if scope.text.is_none() && is_blank(&text) && !context.preformatted {
            return;
        }
        let piece = |text: &str| {
            Piece::Text(TextPiece {
                text: text.into(),
                marks: context.marks,
                language: context.language.clone(),
                link: context.link.clone(),
                preformatted: context.preformatted,
            })
        };
        let pieces = &mut scope.open(context).pieces;
        if !context.preformatted {
            pieces.push(piece(&text));
            return;
        }
        for (index, line) in text.split('\n').enumerate() {
            if index > 0 {
                pieces.push(Piece::HardBreak);
            }
            if !line.is_empty() {
                pieces.push(piece(line));
            }
        }
    }

    /// Leaves out a hidden element and says so.
    fn skip_hidden(&mut self, element: &Element) {
        let hidden = utf16_length(&visible_text(element)) as usize;
        if hidden > 0 {
            self.count(Severity::Loss, IssueKind::HiddenText, "hidden text omitted", hidden);
        }
    }

    fn visit(
        &mut self,
        element: &Element,
        inherited: &Context,
        scope: &mut Scope,
        is_note: bool,
    ) -> Result<(), ImportError> {
        let name = element.name.as_str();
        if is_skipped(name) {
            return Ok(());
        }
        if is_hidden(element) {
            self.skip_hidden(element);
            // Ids inside still lead somewhere: to the next block.
            scope.pending.extend(element.id());
            collect_ids(element, &mut scope.pending);
            return Ok(());
        }
        if !is_note && let Some(note) = self.detached.get(&element.serial).cloned() {
            return self.convert_note(element, note, inherited);
        }
        let mut context = inherited.clone();
        if let Some(language) = language(element) {
            context.language = Some(language);
        }
        let own_id = element.id().filter(|_| !is_note);

        let is_block = heading_level(name).is_some()
            || is_container(name)
            || matches!(
                name,
                "p" | "pre" | "ul" | "ol" | "menu" | "dir" | "blockquote" | "hr" | "img" | "image" | "svg"
            );
        if is_block {
            self.flush(scope);
            scope.pending.extend(own_id);
            scope.in_line_of_image = false;
            self.visit_block(element, context, scope)?;
            scope.in_line_of_image = matches!(name, "img" | "svg");
            return Ok(());
        }
        match name {
            "br" => {
                let is_shown = scope.text.is_some() || !take(&mut scope.in_line_of_image);
                scope.add_anchors(own_id, &context);
                if is_shown {
                    scope.open(&context).pieces.push(Piece::HardBreak);
                }
                return Ok(());
            }
            "a" => return self.visit_link(element, context, scope, own_id),
            "em" | "i" | "cite" | "dfn" | "var" => context.marks.emphasis = true,
            "b" | "strong" => context.marks.strong = true,
            _ if is_dropped_formatting(name) => self.note(Severity::Loss, IssueKind::DroppedFormatting, name),
            _ if is_transparent(name) => {}
            _ => self.note(Severity::Loss, IssueKind::UnsupportedElement, name),
        }
        scope.add_anchors(own_id, &context);
        self.visit_children(element, &context, scope)
    }

    fn visit_block(&mut self, element: &Element, mut context: Context, scope: &mut Scope) -> Result<(), ImportError> {
        let name = element.name.as_str();
        match name {
            "ul" | "ol" | "menu" | "dir" => return self.list(element, &context, scope),
            "blockquote" => {
                let mut inner = Scope::default();
                self.visit_children(element, &context.inside_block(), &mut inner)?;
                let blocks = self.close(inner);
                if !blocks.is_empty() {
                    self.emit(Content::Quotation { blocks }, context.own_language(), scope);
                }
                return Ok(());
            }
            "hr" => {
                self.emit(Content::SceneBreak, None, scope);
                return Ok(());
            }
            "img" => return self.image(element.attribute("src"), element.attribute("alt"), scope),
            "svg" => {
                if element.descendants("image").next().is_none() {
                    self.note(Severity::Loss, IssueKind::UnsupportedElement, name);
                }
                self.visit_children(element, &context, scope)?;
                self.flush(scope);
                return Ok(());
            }
            // Of SVG.
            "image" => {
                let source = element.attribute_in(XLINK, "href").or_else(|| element.attribute("href"));
                return self.image(source, None, scope);
            }
            "pre" => {
                context.preformatted = true;
                context.heading = None;
                self.note(Severity::Loss, IssueKind::DroppedFormatting, name);
            }
            "p" => context.heading = None,
            "table" | "dl" => self.note(Severity::Loss, IssueKind::UnsupportedElement, name),
            _ => context.heading = heading_level(name).or(context.heading),
        }
        context.block_language.clone_from(&context.language);
        self.visit_children(element, &context, scope)?;
        self.flush(scope);
        Ok(())
    }

    fn list(&mut self, element: &Element, context: &Context, scope: &mut Scope) -> Result<(), ImportError> {
        let mut list = List { ordered: element.name == "ol", start: None, style: ListStyle::Decimal, items: vec![] };
        if list.ordered {
            list.style = match element.attribute("type") {
                Some("a") => ListStyle::LowerAlpha,
                Some("A") => ListStyle::UpperAlpha,
                Some("i") => ListStyle::LowerRoman,
                Some("I") => ListStyle::UpperRoman,
                _ => ListStyle::Decimal,
            };
            // As in browsers, a number that does not fit 32 bits is no start.
            list.start = element.attribute("start").and_then(|start| start.trim().parse::<i32>().ok()).map(Into::into);
            if element.attribute("reversed").is_some() {
                self.note(Severity::Loss, IssueKind::Numbering, "reversed list");
            }
        }
        let mut item_context = context.clone();
        item_context.tree_language.clone_from(&context.language);
        let mut removed_notes = false;
        for child in &element.children {
            let mut inner = Scope::default();
            let child = match child {
                Node::Text(text) => {
                    if !is_blank(text) {
                        self.text(text, &item_context, &mut inner);
                        list.items.push(ListItem { blocks: self.close(inner), ..ListItem::default() });
                    }
                    continue;
                }
                Node::Element(child) => child,
            };
            if is_skipped(&child.name) {
                continue;
            }
            if is_hidden(child) {
                self.skip_hidden(child);
                continue;
            }
            if let Some(note) = self.detached.get(&child.serial).cloned() {
                self.convert_note(child, note, context)?;
                removed_notes = true;
                continue;
            }
            let mut context_inside = item_context.clone();
            if let Some(language) = language(child) {
                context_inside.language = Some(language);
            }
            context_inside.block_language.clone_from(&context_inside.language);
            let mut item = ListItem::default();
            if child.name == "li" {
                if child.attribute("value").is_some() {
                    self.note(Severity::Loss, IssueKind::Numbering, "li value");
                }
                self.visit_children(child, &context_inside, &mut inner)?;
                item.blocks = self.close(inner);
                item.anchor = self.issue_anchor(child.id().into_iter().collect());
                item.language = context_inside.own_language();
            } else {
                self.visit(child, &context_inside, &mut inner, false)?;
                item.blocks = self.close(inner);
            }
            list.items.push(item);
        }
        if removed_notes && list.ordered && !list.items.is_empty() {
            let message = "notes were detached from a list that keeps other items";
            self.note(Severity::Warning, IssueKind::Numbering, message);
        }
        if !list.items.is_empty() {
            self.emit(Content::List(list), context.own_language(), scope);
        }
        Ok(())
    }

    fn image(&mut self, source: Option<&str>, alt: Option<&str>, scope: &mut Scope) -> Result<(), ImportError> {
        let Some(source) = source.filter(|source| !source.trim().is_empty()) else { return Ok(()) };
        if scheme(source).is_some() {
            self.note(Severity::Loss, IssueKind::ExternalResource, source);
            return Ok(());
        }
        let Some(target) = resolve(source, self.path).path.filter(|target| !target.is_empty()) else {
            self.note(Severity::Warning, IssueKind::UnsafeReference, source);
            return Ok(());
        };
        let Book { archive, resources, report, .. } = &mut self.book;
        let resource = resources.register(&target, Some(self.path), archive, report)?;
        let alt = alt.map(collapse_whitespace).filter(|alt| !alt.is_empty());
        self.emit(Content::Image(Image { resource, alt }), None, scope);
        Ok(())
    }

    fn visit_link(
        &mut self,
        element: &Element,
        mut context: Context,
        scope: &mut Scope,
        own_id: Option<String>,
    ) -> Result<(), ImportError> {
        scope.add_anchors(own_id, &context);
        // Links do not nest.
        let href = element.attribute("href").map(str::trim).filter(|href| !href.is_empty() && context.link.is_none());
        if let Some(href) = href {
            let target = match self.link_target(element, href) {
                Some(Linked::Note(note)) => {
                    scope.open(&context).pieces.push(Piece::NoteRef(note));
                    let mut inside = vec![];
                    collect_ids(element, &mut inside);
                    scope.add_anchors(inside, &context);
                    if element.descendants("img").chain(element.descendants("image")).next().is_some() {
                        self.note(Severity::Loss, IssueKind::UnsupportedElement, "image in a note reference");
                    }
                    return Ok(());
                }
                Some(Linked::Text(target)) => Some(target),
                None => None,
            };
            context.link = target.map(|target| {
                self.links += 1;
                Rc::new(LinkInfo { serial: self.links, target })
            });
        }
        self.visit_children(element, &context, scope)
    }

    /// What a link becomes. One that leads nowhere is plain text, which the report says.
    fn link_target(&mut self, element: &Element, href: &str) -> Option<Linked> {
        if let Some(scheme) = scheme(href) {
            if is_known_scheme(&scheme) {
                return Some(Linked::Text(LinkTarget::External { url: href.into() }));
            }
            self.note(Severity::Loss, IssueKind::BrokenLink, format!("unsupported link scheme: {href}"));
            return None;
        }
        let reference = resolve(href, self.path);
        let Some(path) = reference.path else {
            self.note(Severity::Warning, IssueKind::UnsafeReference, href);
            return None;
        };
        let Some(entry) = self.book.chapter_ids.get(&path).cloned() else {
            self.note(
                Severity::Loss,
                IssueKind::BrokenLink,
                format!("link to a file outside the reading order: {href}"),
            );
            return None;
        };
        let fragment = reference.fragment.filter(|fragment| !fragment.is_empty());
        let in_this_file = path == self.path;
        if let Some(fragment) = &fragment {
            let is_marked =
                || element.has_token(EPUB, "type", &["noteref"]) || element.has_token("", "role", &["doc-noteref"]);
            let target = match self.note_ids.get(fragment) {
                Some(note) if in_this_file => Some(NoteTarget::Local(note.clone())),
                // A reference to another chapter is one of a note only when it is marked.
                _ if !in_this_file && is_marked() => {
                    Some(NoteTarget::Qualified { entry: entry.clone(), anchor: fragment.clone() })
                }
                _ => None,
            };
            if let Some(target) = target {
                let label = visible_text(element);
                if !label.is_empty() {
                    return Some(Linked::Note(NoteRef { label, target }));
                }
                if !in_this_file {
                    self.note(Severity::Warning, IssueKind::EmptyNoteLabel, href);
                }
            }
        }
        Some(Linked::Text(LinkTarget::Entry { entry, anchor: fragment }))
    }

    fn convert_note(&mut self, element: &Element, id: String, context: &Context) -> Result<(), ImportError> {
        let context = Context {
            language: context.language.clone(),
            block_language: context.language.clone(),
            tree_language: self.language.clone(),
            ..Context::default()
        };
        let mut scope = Scope::default();
        let before = self.fragments.len();
        self.visit(element, &context, &mut scope, true)?;
        let blocks = self.close(scope);
        // Places inside the note are not in the main flow, where links and references look for an anchor.
        for name in &self.fragments[before..] {
            self.places.insert(name.clone(), Place::Note(id.clone()));
        }
        self.notes.insert(id.clone(), blocks);
        if let Some(fragment) = element.id() {
            self.register(fragment, Place::Note(id));
        }
        Ok(())
    }

    // Text blocks

    /// Makes a block of the collected pieces, or leaves their anchors to the next one when there is no text.
    fn flush(&mut self, scope: &mut Scope) {
        let Some(text) = scope.text.take() else { return };
        let pieces = collapse(text.pieces);
        if !pieces.iter().any(|piece| matches!(piece, Piece::Text(_) | Piece::NoteRef(_))) {
            scope.pending.extend(pieces.into_iter().filter_map(|piece| match piece {
                Piece::Anchor(name) => Some(name),
                _ => None,
            }));
            return;
        }
        let inlines = self.inlines(pieces, &text.language);
        let language = text.language.as_deref().filter(|_| text.language != text.tree_language).map(Into::into);
        let content = match text.heading {
            Some(level) => Content::Heading { level, inlines },
            None => Content::Paragraph { inlines },
        };
        self.emit(content, language, scope);
    }

    fn inlines(&mut self, pieces: Vec<Piece>, block_language: &Language) -> Vec<Inline> {
        let mut result = vec![];
        let mut open_link = None;
        for piece in pieces {
            let link = match &piece {
                Piece::Text(piece) => piece.link.clone(),
                _ => None,
            };
            let serial = link.as_ref().map(|link| link.serial);
            match piece {
                Piece::Text(piece) => {
                    let language = piece.language.filter(|language| Some(language) != block_language.as_ref());
                    let run =
                        TextRun { text: piece.text, language: language.as_deref().map(Into::into), marks: piece.marks };
                    match (link, result.last_mut()) {
                        (Some(_), Some(Inline::Link(last))) if serial == open_link => append_run(&mut last.runs, run),
                        (Some(link), _) => {
                            result.push(Inline::Link(Link { target: link.target.clone(), runs: vec![run] }));
                        }
                        (None, Some(Inline::Text(last)))
                            if last.marks == run.marks && last.language == run.language =>
                        {
                            last.text.push_str(&run.text);
                        }
                        (None, _) => result.push(Inline::Text(run)),
                    }
                }
                Piece::Anchor(name) => result.extend(self.issue_anchor(vec![name]).map(Inline::Anchor)),
                Piece::NoteRef(note) => result.push(Inline::NoteRef(note)),
                Piece::HardBreak => result.push(Inline::HardBreak),
            }
            open_link = serial;
        }
        result
    }
}

enum Linked {
    Note(NoteRef),
    Text(LinkTarget),
}

pub(crate) fn append_run(runs: &mut Vec<TextRun>, run: TextRun) {
    match runs.last_mut() {
        Some(last) if last.marks == run.marks && last.language == run.language => last.text.push_str(&run.text),
        _ => runs.push(run),
    }
}

/// The ids of everything below an element.
fn collect_ids(element: &Element, result: &mut Vec<String>) {
    for child in element.elements() {
        result.extend(child.id());
        collect_ids(child, result);
    }
}

impl Scope {
    fn open(&mut self, context: &Context) -> &mut TextBlock {
        self.text.get_or_insert_with(|| TextBlock {
            heading: context.heading,
            language: context.block_language.clone(),
            tree_language: context.tree_language.clone(),
            pieces: vec![],
        })
    }

    fn add_anchors(&mut self, names: impl IntoIterator<Item = String>, context: &Context) {
        for name in names {
            self.open(context).pieces.push(Piece::Anchor(name));
        }
    }
}

/// HTML white space over a whole block: a run of it is one space, with none at the start of a line or before a break. A
/// no-break space stays.
fn collapse(pieces: Vec<Piece>) -> Vec<Piece> {
    /// Removes the space at the end of the line, which can lie before anchors.
    fn trim_line(result: &mut Vec<Piece>) {
        for index in (0..result.len()).rev() {
            match &mut result[index] {
                Piece::Anchor(_) => {}
                Piece::Text(piece) if !piece.preformatted && piece.text.ends_with(' ') => {
                    piece.text.pop();
                    if !piece.text.is_empty() {
                        return;
                    }
                    result.remove(index);
                }
                _ => return,
            }
        }
    }

    let mut result = vec![];
    // Whether a space here shows nothing: at the start of a line or after another space.
    let mut skips_space = true;
    for piece in pieces {
        match piece {
            Piece::Text(piece) if !piece.preformatted => {
                let mut text = String::with_capacity(piece.text.len());
                for c in piece.text.chars() {
                    let is_space = c.is_ascii_whitespace();
                    if !(is_space && skips_space) {
                        text.push(if is_space { ' ' } else { c });
                    }
                    skips_space = is_space;
                }
                if !text.is_empty() {
                    result.push(Piece::Text(TextPiece { text, ..piece }));
                }
            }
            Piece::HardBreak => {
                trim_line(&mut result);
                result.push(piece);
                skips_space = true;
            }
            Piece::Anchor(_) => result.push(piece),
            Piece::Text(_) | Piece::NoteRef(_) => {
                result.push(piece);
                skips_space = false;
            }
        }
    }
    trim_line(&mut result);
    // A line break at the end of a block shows nothing; one at the start is a blank line and stays.
    while matches!(result.last(), Some(Piece::HardBreak)) {
        result.pop();
    }
    result
}
