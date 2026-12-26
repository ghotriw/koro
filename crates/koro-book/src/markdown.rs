//! Markdown as a chapter document.
//!
//! Text that was written as plain text goes through here too, so nothing of it may vanish: a single line break stays a
//! line break; HTML, tables and code are shown as they are written, line by line; and `[Name]: words` is text, not the
//! definition of a link.

use std::borrow::Cow;
use std::collections::HashSet;
use std::ops::Range;

use pulldown_cmark::{Event, LinkType, Options, Parser, Tag, TagEnd};

use crate::document::*;
use crate::epub::{append_run, is_known_scheme, scheme};

pub fn markdown_document(markdown: &str) -> ChapterDocument {
    parse(markdown, &[]).document
}

pub(crate) struct Parsed {
    pub document: ChapterDocument,
    /// For each text run in reading order, whether it comes from one of the marked parts.
    pub marked_runs: Vec<bool>,
}

/// Containers inside containers. Those that lie deeper give their blocks to the last one that counts: a line of `>` signs
/// must not make a document that cannot be read again.
const MAX_DEPTH: usize = 100;

const OPTIONS: Options = Options::ENABLE_STRIKETHROUGH;

/// `marked` are parts of the source in ascending order. No run has text both from inside and from outside of them.
pub(crate) fn parse(markdown: &str, marked: &[Range<usize>]) -> Parsed {
    let (source, inserted) = without_false_definitions(markdown);
    let is_marked = |offset: usize| {
        let offset = offset - inserted.partition_point(|&at| at < offset);
        let next = marked.partition_point(|part| part.end <= offset);
        marked.get(next).is_some_and(|part| part.contains(&offset))
    };
    let mut builder = Builder::default();
    for (event, range) in Parser::new_ext(&source, OPTIONS).into_offset_iter() {
        if let Event::Code(code) = event {
            for (index, (offset, line)) in code_lines(&code, &source[range.clone()]).into_iter().enumerate() {
                if index > 0 {
                    builder.line_break();
                }
                if !line.is_empty() {
                    builder.run(line, is_marked(range.start + offset));
                }
            }
        } else {
            builder.event(event, range.start, &is_marked);
        }
    }
    builder.close_text();
    Parsed { document: ChapterDocument::new(builder.blocks), marked_runs: builder.marked_runs }
}

/// A transcript has lines such as `[Anna]: Yes`. Markdown takes them for definitions of links and shows nothing. Here only
/// one that has the address of a page and that a link uses is a definition; the others get a backslash. Also returns
/// where characters were added.
fn without_false_definitions(markdown: &str) -> (Cow<'_, str>, Vec<usize>) {
    let is_address = |text: &str| scheme(text).is_some_and(|scheme| is_known_scheme(&scheme));
    // Labels are compared without case, and with any white space as one space.
    let key = |label: &str| label.split_whitespace().collect::<Vec<_>>().join(" ").to_lowercase();
    let mut source = Cow::Borrowed(markdown);
    let mut all_inserted: Vec<usize> = vec![];
    loop {
        let parser = Parser::new_ext(&source, OPTIONS);
        let definitions = parser.reference_definitions().iter();
        let definitions: Vec<(String, bool, usize)> = definitions
            .filter_map(|(label, definition)| {
                let start = definition.span.start + source[definition.span.clone()].find('[')?;
                Some((key(label), is_address(&definition.dest), start))
            })
            .collect();
        if definitions.is_empty() {
            return (source, all_inserted);
        }
        let mut used = HashSet::new();
        // What is shown as it is written would show the backslash too.
        let mut literal: Vec<Range<usize>> = vec![];
        for (event, range) in parser.into_offset_iter() {
            match event {
                Event::Start(Tag::Link { link_type, id, .. } | Tag::Image { link_type, id, .. })
                    if matches!(link_type, LinkType::Reference | LinkType::Collapsed | LinkType::Shortcut) =>
                {
                    used.insert(key(&id));
                }
                Event::Start(Tag::CodeBlock(_)) | Event::Code(_) | Event::Html(_) | Event::InlineHtml(_) => {
                    literal.push(range);
                }
                _ => {}
            }
        }
        let (real, others): (Vec<_>, Vec<_>) =
            definitions.into_iter().partition(|(label, has_address, _)| *has_address && used.contains(label));
        let real: HashSet<usize> = real.into_iter().map(|(_, _, start)| start).collect();
        let mut found: Vec<usize> = others.into_iter().map(|(_, _, start)| start).collect();
        // Of definitions with one label only the first is listed, so look for the others too.
        // A line that gets a backslash is a paragraph, and a definition cannot follow one without a blank line.
        let mut parted = vec![];
        let mut after_text = false;
        let mut start = 0;
        for line in source.split_inclusive('\n') {
            let text = line.trim_start_matches(|c: char| c.is_ascii_digit() || " \t>*+-.)".contains(c));
            let at = start + line.len() - text.len();
            if real.contains(&at) && after_text {
                parted.push(start);
            }
            after_text = !line.trim_matches(|c: char| c.is_whitespace() || c == '>').is_empty();
            start += line.len();
            let next = literal.partition_point(|range| range.end <= at);
            let is_literal = literal.get(next).is_some_and(|range| range.contains(&at));
            if is_definition(text) && !real.contains(&at) && !is_literal {
                found.push(at);
            }
        }
        if found.is_empty() {
            return (source, all_inserted);
        }
        let mut added: Vec<(usize, char)> = found.into_iter().map(|at| (at, '\\')).collect();
        added.extend(parted.into_iter().map(|at| (at, '\n')));
        added.sort_unstable();
        added.dedup();

        let mut escaped = String::with_capacity(source.len() + added.len());
        let mut copied = 0;
        for &(at, character) in &added {
            escaped.push_str(&source[copied..at]);
            escaped.push(character);
            copied = at;
        }
        escaped.push_str(&source[copied..]);
        // Both in places of the text that has the additions.
        let shift = |at: usize| at + added.partition_point(|&(other, _)| other <= at);
        let mut inserted: Vec<usize> = all_inserted.iter().map(|&at| shift(at)).collect();
        inserted.extend(added.iter().enumerate().map(|(index, &(at, _))| at + index));
        inserted.sort_unstable();
        (source, all_inserted) = (escaped.into(), inserted);
    }
}

/// Whether a line begins with `[label]:`.
fn is_definition(line: &str) -> bool {
    line.strip_prefix('[').and_then(|label| label[find_bracket(label)?..].strip_prefix("]:")).is_some()
}

/// The first square bracket without a backslash before it.
pub(crate) fn find_bracket(text: &str) -> Option<usize> {
    let mut escaped = false;
    text.find(|c| {
        let found = !escaped && matches!(c, '[' | ']');
        escaped = !escaped && c == '\\';
        found
    })
}

/// The lines of code inside a text, each with its offset in `source`, which has the marks around the code. The parser
/// gives them as one line.
fn code_lines<'a>(code: &'a str, source: &str) -> Vec<(usize, &'a str)> {
    let marks = source.len() - source.trim_start_matches('`').len();
    let inner = &source[marks..source.len() - marks];
    let mut result = vec![];
    let mut rest = code;
    let mut offset = marks;
    let mut lines = inner.split('\n').peekable();
    while let Some(line) = lines.next() {
        let at = offset;
        offset += line.len() + 1;
        if lines.peek().is_none() {
            result.push((at, rest));
            break;
        }
        // A blank first line is not in the code. A line inside a quotation or list has its marks before it.
        if result.is_empty() && line.trim().is_empty() {
            continue;
        }
        let is_mark = |c: char| matches!(c, ' ' | '\t' | '>');
        let starts = line.char_indices().take_while(|(_, c)| is_mark(*c)).map(|(index, c)| index + c.len_utf8());
        let shown = std::iter::once(0).chain(starts).map(|start| &line[start..]).find_map(|line| {
            let after = rest.strip_prefix(line)?;
            (after.is_empty() || after.starts_with(' '))
                .then_some((line.len(), after.strip_prefix(' ').unwrap_or(after)))
        });
        let Some((length, after)) = shown else { return vec![(0, code)] };
        result.push((at, &rest[..length]));
        rest = after;
    }
    result
}

#[derive(Default)]
struct Builder {
    /// Of the innermost open container.
    blocks: Vec<Block>,
    /// The containers around it, each with the blocks before it.
    open: Vec<(Vec<Block>, Container)>,
    text: Option<TextBlock>,
    marked_runs: Vec<bool>,
    emphasis: usize,
    strong: usize,
    /// The address, and whether a run of the link is already there.
    link: Option<(String, bool)>,
}

enum Container {
    Quotation,
    List(List),
    Item,
    TooDeep,
}

struct TextBlock {
    heading: Option<u8>,
    inlines: Vec<Inline>,
}

impl Builder {
    fn event(&mut self, event: Event, offset: usize, is_marked: &impl Fn(usize) -> bool) {
        match event {
            Event::Start(tag) => self.start(tag),
            Event::End(TagEnd::Heading(level)) => {
                // A line with only `#` is text.
                if let Some(text) = &mut self.text
                    && text.inlines.is_empty()
                {
                    text.heading = None;
                    self.run(&"#".repeat(level as usize), is_marked(offset));
                }
                self.close_text();
            }
            Event::End(TagEnd::Item) => {
                // A line with only `1.`: a number is shown before a text, though it be empty.
                if self.text.is_none()
                    && self.blocks.is_empty()
                    && let [.., (_, Container::List(List { ordered: true, .. })), (_, Container::Item)] = &self.open[..]
                {
                    self.run("", is_marked(offset));
                }
                self.leave();
            }
            Event::End(tag) => self.end(tag),
            Event::Text(text) | Event::Html(text) | Event::InlineHtml(text) => {
                let mut offset = offset;
                for (index, line) in text.split('\n').enumerate() {
                    if index > 0 {
                        self.line_break();
                    }
                    if !line.is_empty() {
                        self.run(line, is_marked(offset));
                    }
                    offset += line.len() + 1;
                }
            }
            Event::SoftBreak | Event::HardBreak => self.line_break(),
            Event::Rule => {
                self.close_text();
                self.blocks.push(Content::SceneBreak.into());
            }
            // Code is given line by line. The extensions of the rest are off.
            Event::Code(_) => {}
            Event::InlineMath(_) | Event::DisplayMath(_) | Event::FootnoteReference(_) | Event::TaskListMarker(_) => {}
        }
    }

    fn start(&mut self, tag: Tag) {
        match tag {
            Tag::Heading { level, .. } => {
                self.close_text();
                self.text = Some(TextBlock { heading: Some(level as u8), inlines: vec![] });
            }
            Tag::BlockQuote(_) => self.enter(Container::Quotation),
            Tag::List(start) => {
                let ordered = start.is_some();
                let start = start.filter(|start| *start != 1).map(|start| start as i64);
                self.enter(Container::List(List { ordered, start, style: ListStyle::Decimal, items: vec![] }));
            }
            Tag::Item => self.enter(Container::Item),
            Tag::Emphasis => self.emphasis += 1,
            Tag::Strong => self.strong += 1,
            Tag::Link { link_type, dest_url, .. } => {
                let url =
                    if link_type == LinkType::Email { format!("mailto:{dest_url}") } else { dest_url.into_string() };
                self.link = scheme(&url).is_some_and(|scheme| is_known_scheme(&scheme)).then_some((url, false));
            }
            // The description of an image stands for it. The rest are inline, or their extensions are off.
            Tag::Image { .. } | Tag::Strikethrough | Tag::Superscript | Tag::Subscript => {}
            _ => self.close_text(),
        }
    }

    fn end(&mut self, tag: TagEnd) {
        match tag {
            TagEnd::BlockQuote(_) | TagEnd::List(_) | TagEnd::Item => self.leave(),
            TagEnd::Emphasis => self.emphasis -= 1,
            TagEnd::Strong => self.strong -= 1,
            TagEnd::Link => self.link = None,
            TagEnd::Image | TagEnd::Strikethrough | TagEnd::Superscript | TagEnd::Subscript => {}
            _ => self.close_text(),
        }
    }

    fn enter(&mut self, container: Container) {
        self.close_text();
        // A list needs room for its items too: one without the other would lose them.
        let needed = if matches!(container, Container::List(_)) { 2 } else { 1 };
        let container = if self.open.len() + needed <= MAX_DEPTH { container } else { Container::TooDeep };
        self.open.push((std::mem::take(&mut self.blocks), container));
    }

    fn leave(&mut self) {
        self.close_text();
        let Some((outer, container)) = self.open.pop() else { return };
        let blocks = std::mem::replace(&mut self.blocks, outer);
        match container {
            Container::TooDeep => self.blocks.extend(blocks),
            Container::Quotation if blocks.is_empty() => {}
            Container::Quotation => self.blocks.push(Content::Quotation { blocks }.into()),
            // A line with only `*` is how books part their scenes.
            Container::List(list) if !list.ordered && list.items.iter().all(|item| item.blocks.is_empty()) => {
                self.blocks.push(Content::SceneBreak.into());
            }
            Container::List(list) => self.blocks.push(Content::List(list).into()),
            Container::Item => {
                if let Some((_, Container::List(list))) = self.open.last_mut() {
                    list.items.push(ListItem { blocks, ..ListItem::default() });
                }
            }
        }
    }

    fn inlines(&mut self) -> &mut Vec<Inline> {
        // A short list item has its text without a paragraph around it.
        &mut self.text.get_or_insert_with(|| TextBlock { heading: None, inlines: vec![] }).inlines
    }

    fn line_break(&mut self) {
        self.inlines().push(Inline::HardBreak);
        if let Some((_, has_run)) = &mut self.link {
            *has_run = false;
        }
    }

    fn run(&mut self, text: &str, is_marked: bool) {
        let marks = Marks { emphasis: self.emphasis > 0, strong: self.strong > 0 };
        let run = TextRun { text: text.into(), language: None, marks };
        // Whether the run before this one can take its text.
        let joins = self.marked_runs.last() == Some(&is_marked);
        let link = self.link.as_mut().map(|(url, has_run)| (url.clone(), std::mem::replace(has_run, true)));
        let inlines = self.inlines();
        let count = |inlines: &[Inline]| match inlines.last() {
            Some(Inline::Link(link)) => link.runs.len(),
            _ => inlines.len(),
        };
        let before = (inlines.len(), count(inlines));
        match (link, inlines.last_mut()) {
            (Some((_, true)), Some(Inline::Link(last))) if joins => append_run(&mut last.runs, run),
            (Some((_, true)), Some(Inline::Link(last))) => last.runs.push(run),
            (Some((url, _)), _) => {
                inlines.push(Inline::Link(Link { target: LinkTarget::External { url }, runs: vec![run] }));
            }
            (None, Some(Inline::Text(last))) if joins && last.marks == marks => last.text.push_str(text),
            (None, _) => inlines.push(Inline::Text(run)),
        }
        if before != (inlines.len(), count(inlines)) {
            self.marked_runs.push(is_marked);
        }
    }

    fn close_text(&mut self) {
        let Some(TextBlock { heading, mut inlines }) = self.text.take() else { return };
        while inlines.last() == Some(&Inline::HardBreak) {
            inlines.pop();
        }
        if !inlines.is_empty() {
            let content = match heading {
                Some(level) => Content::Heading { level, inlines },
                None => Content::Paragraph { inlines },
            };
            self.blocks.push(content.into());
        }
    }
}
