//! The description of a book as plain text. Many files have HTML in it, escaped and often not well formed.

use super::entities;
use super::xml::{Element, Node, collapse_whitespace, without_soft_hyphens};

const PARAGRAPHS: [&str; 20] = [
    "html",
    "body",
    "p",
    "div",
    "h1",
    "h2",
    "h3",
    "h4",
    "h5",
    "h6",
    "ul",
    "ol",
    "dl",
    "blockquote",
    "hr",
    "table",
    "pre",
    "section",
    "article",
    "center",
];
const LINES: [&str; 5] = ["br", "li", "tr", "dt", "dd"];
const INLINE: [&str; 22] = [
    "a", "abbr", "b", "big", "cite", "code", "del", "em", "font", "i", "img", "ins", "q", "s", "small", "span",
    "strike", "strong", "sub", "sup", "tbody", "u",
];

/// What is inside is not shown.
const HIDDEN: [&str; 3] = ["head", "style", "script"];

/// Lines, with an empty one between paragraphs. `None` when nothing is left.
pub fn description(element: &Element) -> Option<String> {
    let mut source = String::new();
    collect(element, &mut source);
    let text = plain(&source);
    (!text.is_empty()).then_some(text)
}

/// The content as it would be written escaped, so that both ways are read alike.
fn collect(element: &Element, source: &mut String) {
    for child in &element.children {
        match child {
            Node::Text(text) => source.push_str(text),
            Node::Element(child) => {
                source.push_str(&format!("<{}>", child.name));
                collect(child, source);
                // HTML has no end of a `br`, and reads one as another break.
                if child.name != "br" {
                    source.push_str(&format!("</{}>", child.name));
                }
            }
        }
    }
}

fn plain(source: &str) -> String {
    let text = without_markup(source);
    let text = entities::decode(&text);
    let mut result = String::new();
    let mut is_apart = false;
    for line in without_soft_hyphens(&text).lines() {
        let line = collapse_whitespace(line);
        // A paragraph with nothing but a no-break space is empty too.
        if line.trim().is_empty() {
            is_apart = true;
            continue;
        }
        if !result.is_empty() {
            result.push_str(if is_apart { "\n\n" } else { "\n" });
        }
        result.push_str(&line);
        is_apart = false;
    }
    result
}

/// The text with line breaks for the tags that make them. Only without markup are those of the source kept. Reads the
/// source once: a search that found no end is not made again for the next `<`.
fn without_markup(source: &str) -> String {
    let unbroken = |c| if matches!(c, '\n' | '\r') { ' ' } else { c };
    let mut text = String::new();
    let mut is_html = false;
    let (mut start, mut index) = (0, 0);
    let (mut has_comments, mut has_quotes, mut has_ends) = (true, true, [true; HIDDEN.len()]);
    while let Some(found) = source[index..].find('<') {
        index += found;
        let rest = &source[index..];
        let name = tag_name(rest);
        let (length, left) = if rest.starts_with("<!--") {
            let end = if has_comments { rest.find("-->") } else { None };
            has_comments = end.is_some();
            (end.map(|end| end + 3), "")
        } else if rest.get(..9).is_some_and(|start| start.eq_ignore_ascii_case("<!doctype")) {
            let Some(end) = rest.find('>') else { break };
            (Some(end + 1), "")
        } else if let Some(hidden) = HIDDEN.iter().position(|hidden| name.eq_ignore_ascii_case(hidden)) {
            let is_start = !rest.starts_with("</");
            let end = if is_start && has_ends[hidden] { end_of_hidden(rest, HIDDEN[hidden]) } else { None };
            has_ends[hidden] &= !is_start || end.is_some();
            (end, "\n\n")
        } else if let Some(left) = left_by_tag(name) {
            let mut end = if has_quotes { end_of_tag(rest) } else { None };
            if end.is_none() {
                // A quote without its end, here or further on: from now on the first `>` is the end.
                has_quotes = false;
                end = rest.find('>');
            }
            let Some(end) = end else { break };
            (Some(end + 1), left)
        } else {
            (None, "")
        };
        let Some(length) = length else {
            index += 1;
            continue;
        };
        is_html = true;
        text.extend(source[start..index].chars().map(unbroken));
        text.push_str(left);
        index += length;
        start = index;
    }
    if !is_html {
        return source.into();
    }
    text.extend(source[start..].chars().map(unbroken));
    text
}

/// The name in the tag `text` starts with, also in that of an end. Empty when it can be none: an address such as
/// `<a@example.com>` is text.
fn tag_name(text: &str) -> &str {
    let rest = text[1..].strip_prefix('/').unwrap_or(&text[1..]);
    // One more than the longest name, so that a longer word is none of them.
    let length = rest.bytes().take(11).take_while(u8::is_ascii_alphanumeric).count();
    let is_whole = rest[length..].starts_with(|c: char| c.is_ascii_whitespace() || matches!(c, '/' | '>'));
    if is_whole { &rest[..length] } else { "" }
}

/// What a tag leaves. One of another name is text.
fn left_by_tag(name: &str) -> Option<&'static str> {
    match name.to_ascii_lowercase().as_str() {
        name if PARAGRAPHS.contains(&name) => Some("\n\n"),
        name if LINES.contains(&name) => Some("\n"),
        "td" | "th" => Some(" "),
        name if INLINE.contains(&name) => Some(""),
        _ => None,
    }
}

/// Where the hidden element `text` starts with ends. `None` without its end: then it is text.
fn end_of_hidden(text: &str, name: &str) -> Option<usize> {
    let (end, _) = text.match_indices("</").find(|(at, _)| tag_name(&text[*at..]).eq_ignore_ascii_case(name))?;
    Some(end + text[end..].find('>')? + 1)
}

/// The first `>` outside the quoted values of attributes.
fn end_of_tag(text: &str) -> Option<usize> {
    let (mut quote, mut is_value) = (None, false);
    for (index, c) in text.char_indices() {
        match c {
            _ if quote == Some(c) => quote = None,
            _ if quote.is_some() => {}
            '>' => return Some(index),
            '"' | '\'' if is_value => quote = Some(c),
            _ => {}
        }
        is_value = c == '=' || is_value && c.is_ascii_whitespace();
    }
    None
}
