//! The text file of an entry: its encoding, the directives before the text, and the parts that are not spoken.

use std::ops::Range;

use encoding_rs::{UTF_16BE, UTF_16LE};

use crate::document::ChapterDocument;
use crate::markdown::{self, find_bracket};
use crate::projection::{InlineKind, InlineRange, Utf16Range};

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("{0}")]
pub struct TranscriptError(String);

fn invalid<T>(message: impl Into<String>) -> Result<T, TranscriptError> {
    Err(TranscriptError(message.into()))
}

/// Seconds of a recording.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TimeRange {
    pub start: f64,
    pub end: f64,
}

/// A text with its directives read and taken out.
#[derive(Debug, Clone, PartialEq)]
pub struct Transcript {
    /// `{title: "..."}`
    pub title: Option<String>,
    /// `{skip: "0:05"}`: how much of the recording's start to leave out.
    pub skip_seconds: f64,
    /// `{ignore: "1:00-1:10, 2:00-2:05"}`: parts of the recording without this text. Their times count from after the
    /// part that `skip` leaves out, at the recording's own speed.
    pub ignore_ranges: Vec<TimeRange>,
    /// The text without directives. What is stored and edited is the source, which has them.
    pub markdown: String,
    pub document: ChapterDocument,
    /// What the recording does not have, in the main flow's text: parts between `{unspoken}` and `{endunspoken}`, and
    /// lines in brackets.
    pub unspoken: Vec<Utf16Range>,
}

impl Transcript {
    pub fn parse(source: &str) -> Result<Self, TranscriptError> {
        let source = source.replace("\r\n", "\n").replace('\r', "\n");
        let (header, body) = parse_header(&source)?;
        // The body is the end of the source.
        let before = source[..source.len() - body.len()].matches('\n').count();
        let (markdown, unspoken_parts) = take_out_markers(body, before)?;
        let markdown::Parsed { document, marked_runs } = markdown::parse(&markdown, &unspoken_parts);

        let projection = document.projection();
        let mut unspoken: Vec<Utf16Range> = vec![];
        let mut runs = marked_runs.into_iter();
        // The number of a list item belongs to the text after it.
        let mut label: Option<&InlineRange> = None;
        let mut goes_on = false;
        for inline in projection.inlines() {
            match inline.kind {
                InlineKind::ListLabel => {
                    // Of nested items that begin together, the outer one.
                    label = label.filter(|outer| inline.path.starts_with(&outer.path)).or(Some(inline));
                }
                InlineKind::Text => {
                    let own = label.take().filter(|label| inline.path.starts_with(&label.path)).unwrap_or(inline);
                    let start = own.range.location;
                    let is_unspoken = runs.next().unwrap_or(false);
                    match unspoken.last_mut() {
                        Some(last) if is_unspoken && goes_on => last.length = inline.range.end() - last.location,
                        _ if is_unspoken => unspoken.push(Utf16Range::new(start, inline.range.end() - start)),
                        _ => {}
                    }
                    goes_on = is_unspoken;
                }
                _ => {}
            }
        }
        Ok(Self {
            title: header.title,
            skip_seconds: header.skip_seconds,
            ignore_ranges: header.ignore_ranges,
            markdown,
            document,
            unspoken,
        })
    }
}

/// The text of an entry as it is shown: without its directives and the marks of what is not spoken. What makes no sense is
/// shown as it is written: a header with a mistake whole, and a bracket that nothing closes as a bracket.
pub fn text_document(source: &str) -> ChapterDocument {
    let source = source.replace("\r\n", "\n").replace('\r', "\n");
    let body = parse_header(&source).map_or(source.as_str(), |(_, body)| body);
    markdown::markdown_document(&strip_markers(body).text)
}

/// The title in the directives before the text. Reads only those, so it can follow every keystroke in a long text.
pub fn header_title(source: &str) -> Result<Option<String>, TranscriptError> {
    let mut end = 0;
    while source[end..].trim_start_matches([' ', '\t']).starts_with('{') {
        match source[end..].find(['\n', '\r']) {
            Some(line) => end += line + 1,
            None => end = source.len(),
        }
        if source[..end].ends_with('\r') && source[end..].starts_with('\n') {
            end += 1;
        }
    }
    let header = source[..end].replace("\r\n", "\n").replace('\r', "\n");
    Ok(parse_header(&header)?.0.title)
}

/// Reads the bytes of a text file: UTF-8, or UTF-16 with a byte order mark or an unmistakable byte order.
pub fn decode_text(data: &[u8]) -> Result<String, TranscriptError> {
    let (encoding, data) = match data {
        [0xFF, 0xFE, rest @ ..] => (Some(UTF_16LE), rest),
        [0xFE, 0xFF, rest @ ..] => (Some(UTF_16BE), rest),
        [0xEF, 0xBB, 0xBF, rest @ ..] => (None, rest),
        _ if !data.contains(&0) => (None, data),
        _ => match (has_utf16_pattern(data, 1), has_utf16_pattern(data, 0)) {
            (true, false) => (Some(UTF_16LE), data),
            (false, true) => (Some(UTF_16BE), data),
            _ => return invalid("Cannot tell the encoding of the text. Save it as UTF-8, or UTF-16 with a BOM."),
        },
    };
    let text = match encoding {
        Some(encoding) => encoding.decode_without_bom_handling_and_without_replacement(data).map(Into::into),
        None => String::from_utf8(data.into()).ok(),
    };
    match text {
        Some(text) if !text.bytes().any(|byte| byte < 32 && !b"\t\n\r".contains(&byte)) => Ok(text),
        _ => invalid("Save the text as UTF-8, or UTF-16 with a BOM, without control characters."),
    }
}

/// Whether every other byte is often zero, with a run of ordinary text among them. A single zero can be part of a
/// Chinese character or of a damaged file.
fn has_utf16_pattern(data: &[u8], high: usize) -> bool {
    let (mut count, mut run, mut longest) = (0, 0, 0);
    for pair in data.as_chunks::<2>().0 {
        if pair[high] == 0 && matches!(pair[1 - high], 32..=126 | b'\t' | b'\n' | b'\r') {
            count += 1;
            run += 1;
            longest = longest.max(run);
        } else {
            run = 0;
        }
    }
    data.len().is_multiple_of(2) && longest >= 3 && count > data.len() / 4
}

#[derive(Default)]
struct Header {
    title: Option<String>,
    skip_seconds: f64,
    ignore_ranges: Vec<TimeRange>,
}

/// The directives, and the text after them without its blank lines at the start.
fn parse_header(source: &str) -> Result<(Header, &str), TranscriptError> {
    let mut header = Header::default();
    let mut rest = source;
    let mut in_header = true;
    let mut number = 0;
    while !rest.is_empty() {
        let (line, after) = rest.split_once('\n').unwrap_or((rest, ""));
        let line = line.trim();
        number += 1;
        if in_header && let Some(value) = directive(line, "title") {
            header.title = Some(value.into());
        } else if in_header && let Some(value) = directive(line, "skip") {
            header.skip_seconds = parse_time(value).map_err(|error| in_line(number, error))?;
        } else if in_header && let Some(value) = directive(line, "ignore") {
            let ranges = value.split(',').map(parse_range).collect::<Result<_, _>>();
            header.ignore_ranges = ranges.map_err(|error| in_line(number, error))?;
        } else if in_header && ["{title:", "{skip:", "{ignore:"].iter().any(|start| line.starts_with(start)) {
            return invalid(format!("line {number}: Malformed header directive: {line}"));
        } else if line.is_empty() {
            in_header = false;
        } else {
            break;
        }
        rest = after;
    }
    Ok((header, rest))
}

fn in_line(number: usize, error: TranscriptError) -> TranscriptError {
    TranscriptError(format!("line {number}: {error}"))
}

/// The value of `{key: "value"}`.
fn directive<'a>(line: &'a str, key: &str) -> Option<&'a str> {
    let inside = line.strip_prefix('{')?.strip_suffix('}')?.trim();
    let value = inside.strip_prefix(key)?.strip_prefix(':')?.trim();
    // A keyboard can make curly quotes of straight ones.
    const QUOTES: [char; 6] = ['"', '“', '”', '„', '«', '»'];
    value.strip_prefix(QUOTES)?.strip_suffix(QUOTES).filter(|value| !value.contains('"'))
}

/// Seconds, minutes and seconds, or hours, minutes and seconds.
fn parse_time(value: &str) -> Result<f64, TranscriptError> {
    let parts: Option<Vec<f64>> = value.split(':').map(|part| part.parse().ok()).collect();
    let Some(parts) = parts.filter(|parts| parts.len() <= 3) else {
        return invalid(format!("Invalid time value '{value}'"));
    };
    let seconds = parts.iter().fold(0.0, |sum, part| sum * 60.0 + part);
    if !seconds.is_finite() || seconds < 0.0 {
        return invalid(format!("Time must be finite and nonnegative: '{value}'"));
    }
    Ok(seconds)
}

fn parse_range(value: &str) -> Result<TimeRange, TranscriptError> {
    let Some((start, end)) = value.split_once('-') else {
        return invalid(format!("Invalid ignore range '{value}'; expected start-end"));
    };
    let range = TimeRange { start: parse_time(start.trim())?, end: parse_time(end.trim())? };
    if range.end <= range.start {
        return invalid("Ignore range end must be after its start");
    }
    Ok(range)
}

/// What began a part that is not spoken, and so what ends it.
#[derive(Clone, Copy, PartialEq)]
enum Unspoken {
    /// A marker such as `{unspoken}`.
    Marked,
    /// A bracket that its line does not close.
    Bracket,
}

struct Stripped {
    text: String,
    /// The parts of the text that are not spoken.
    unspoken: Vec<Range<usize>>,
    /// The line, counted from 0, of what began and was not ended.
    open: Option<usize>,
}

/// `before` is the number of lines before the body, for an error.
fn take_out_markers(body: &str, before: usize) -> Result<(String, Vec<Range<usize>>), TranscriptError> {
    let Stripped { text, unspoken, open } = strip_markers(body);
    match open {
        Some(line) => invalid(format!("line {}: What begins here as not spoken has no end", before + line + 1)),
        None => Ok((text, unspoken)),
    }
}

/// Takes out the lines that only mark what is not spoken.
fn strip_markers(body: &str) -> Stripped {
    let mut text = String::with_capacity(body.len());
    let mut unspoken: Vec<Range<usize>> = vec![];
    let mut block = None;
    let mut opened = 0;
    let mut number = 0;
    let mut rest = body;
    while !rest.is_empty() {
        let (line, after) = rest.split_at(rest.find('\n').map_or(rest.len(), |end| end + 1));
        let from_here = std::mem::replace(&mut rest, after);
        let trimmed = line.trim();
        let mut line_is_spoken = block.is_none();
        if block.is_none() {
            opened = number;
        }
        number += 1;
        match trimmed.to_lowercase().as_str() {
            "{unspoken}" | "[unspoken]" | "{static}" | "[static]" | "{vocabulary}" => {
                block = Some(Unspoken::Marked);
                continue;
            }
            "{endunspoken}" | "[/unspoken]" | "[endunspoken]" | "{endstatic}" | "[/static]" | "{spoken}" => {
                block = None;
                continue;
            }
            // A heading of the part it begins.
            "[vocabulary]" | "[vocabulary:]" => (block, line_is_spoken) = (Some(Unspoken::Marked), false),
            _ => {
                let (opens, closes) = (trimmed.starts_with('['), trimmed.ends_with(']'));
                if opens && closes && is_in_brackets(trimmed) {
                    line_is_spoken = false;
                } else if opens && !trimmed.contains(']') && !begins_link(from_here) {
                    block = block.or(Some(Unspoken::Bracket));
                    line_is_spoken = false;
                } else if closes && !trimmed.contains('[') && block == Some(Unspoken::Bracket) {
                    block = None;
                }
            }
        }
        let start = text.len();
        text.push_str(line);
        if !line_is_spoken {
            match unspoken.last_mut() {
                Some(last) if last.end == start => last.end = text.len(),
                _ => unspoken.push(start..text.len()),
            }
        }
    }
    Stripped { text, unspoken, open: block.map(|_| opened) }
}

/// Whether a line has nothing but parts in brackets, such as `[Music] [Applause]`. `[page][1]` is a link, and so are two
/// of them with words between.
fn is_in_brackets(line: &str) -> bool {
    let mut depth = 0;
    let mut has_text = false;
    let mut last_closed = None;
    let mut index = 0;
    while let Some(found) = find_bracket(&line[index..]) {
        let at = index + found;
        let between = &line[index..at];
        if depth == 0 && !between.trim().is_empty() {
            return false;
        }
        has_text |= !between.trim().is_empty();
        if line[at..].starts_with('[') {
            if depth == 0 && last_closed == Some(at) {
                return false;
            }
            depth += 1;
        } else if depth == 0 {
            return false;
        } else {
            depth -= 1;
            last_closed = Some(at + 1);
        }
        index = at + 1;
    }
    depth == 0 && has_text && index == line.len()
}

/// Whether the bracket at the start of the text is the label of a link, or of what looks like the definition of one, and
/// ends in a later line of the paragraph.
fn begins_link(text: &str) -> bool {
    let paragraph = text.split("\n\n").next().unwrap_or_default();
    let label = paragraph.trim_start().strip_prefix('[').unwrap_or_default();
    find_bracket(label).is_some_and(|end| ["](", "][", "]:"].iter().any(|after| label[end..].starts_with(after)))
}
