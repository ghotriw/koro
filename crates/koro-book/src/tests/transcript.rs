use crate::*;

fn parse(source: &str) -> Transcript {
    Transcript::parse(source).unwrap()
}

/// The parts that are not spoken, as text.
fn unspoken(transcript: &Transcript) -> Vec<String> {
    let units: Vec<u16> = transcript.document.projection().text().encode_utf16().collect();
    let part = |range: &Utf16Range| &units[range.location as usize..range.end() as usize];
    transcript.unspoken.iter().map(|range| String::from_utf16(part(range)).unwrap()).collect()
}

#[test]
fn directives_are_read_and_taken_out() {
    let source = "{title: \"The book\"}\r\n  { skip: \"1:05\" }\r\n{ignore: \"0:10-0:12.5, 1:00:00 - 1:00:01\"}\r\n\r\n \r\n# One\r\ntext";
    let transcript = parse(source);
    assert_eq!(transcript.title.as_deref(), Some("The book"));
    assert_eq!(transcript.skip_seconds, 65.0);
    let ranges = [TimeRange { start: 10.0, end: 12.5 }, TimeRange { start: 3600.0, end: 3601.0 }];
    assert_eq!(transcript.ignore_ranges, ranges);
    assert_eq!(transcript.markdown, "# One\ntext");
    assert_eq!(transcript.document.projection().text(), "One\ntext");
    // Only before the text.
    assert_eq!(parse("Text\n{title: \"Inside\"}").title, None);
    assert_eq!(parse("\n{title: \"After a blank line\"}").title, None);
}

#[test]
fn malformed_directives_are_errors() {
    for source in [
        "{title: The book}",
        "{skip: \"x\"}",
        "{skip: \"-1\"}",
        "{skip: \"nan\"}",
        "{skip: \"1:2:3:4\"}",
        "{ignore: \"1\"}",
        "{ignore: \"2-1\"}",
        "a\n{unspoken}\nb",
    ] {
        assert!(Transcript::parse(source).is_err(), "{source}");
    }
}

#[test]
fn unspoken_parts_are_shown() {
    let transcript = parse("Before.\n{unspoken}\nread silently\n{endunspoken}\nAfter.");
    assert_eq!(transcript.document.projection().text(), "Before.\nread silently\nAfter.");
    assert_eq!(unspoken(&transcript), ["read silently"]);
}

#[test]
fn markers_leave_the_blank_lines_and_marks_around_them() {
    let transcript = parse("До.\n\n\n{static}\n**🔖 Примітка**\nдва\n\nтри\n{endstatic}\n\nПісля.");
    assert_eq!(transcript.markdown, "До.\n\n\n**🔖 Примітка**\nдва\n\nтри\n\nПісля.");
    assert_eq!(unspoken(&transcript), ["🔖 Примітка\nдва\nтри"]);
}

#[test]
fn lines_in_brackets_are_not_spoken() {
    let transcript =
        parse("One\n[Music]\ntwo [not this] three\n[a note\nof two lines]\nfour\n\n[Vocabulary]\nword\n{spoken}\nfive");
    let text = "One\n[Music]\ntwo [not this] three\n[a note\nof two lines]\nfour\n[Vocabulary]\nword\nfive";
    assert_eq!(transcript.document.projection().text(), text);
    assert_eq!(unspoken(&transcript), ["[Music]", "[a note\nof two lines]", "[Vocabulary]\nword"]);
}

#[test]
fn the_number_of_an_unspoken_item_is_unspoken() {
    let transcript = parse("1. one\n{unspoken}\n2. two\n{endunspoken}\n3. three");
    assert_eq!(transcript.document.projection().text(), "1. one\n2. two\n3. three");
    assert_eq!(unspoken(&transcript), ["2. two"]);
}

/// A backslash put before `[Anna]:` must not move the parts.
#[test]
fn places_are_right_after_lines_that_look_like_links() {
    let transcript = parse("[Anna]: Yes\n[Ben]: No\n{unspoken}\nsilent\n{endunspoken}\n[Anna]: Yes\nend");
    assert_eq!(unspoken(&transcript), ["silent"]);
}

#[test]
fn the_title_follows_an_edited_header() {
    let body = "Chapter one\n{title: \"Inside body\"}";
    let header = "{skip: \"00:00:01\"}\r\n";
    let title = |source: &str| header_title(source).unwrap();
    assert_eq!(title(&format!("{header}  {{title: \"Original\"}}\r\n{body}")).as_deref(), Some("Original"));
    assert_eq!(title(&format!("{header}{body}")), None);
    assert_eq!(title("{title: \"Pasted\"}").as_deref(), Some("Pasted"));
    assert_eq!(title(body), None);
    assert!(header_title("{title: \"half").is_err());
}

fn utf16(text: &str, bytes: fn(u16) -> [u8; 2]) -> Vec<u8> {
    text.encode_utf16().flat_map(bytes).collect()
}

#[test]
fn the_byte_order_is_found_and_its_mark_removed() {
    let text = "{title: \"The book\"}\nFirst page";
    let forms: [(Vec<u8>, &[u8]); 3] = [
        (text.into(), &[0xEF, 0xBB, 0xBF]),
        (utf16(text, u16::to_le_bytes), &[0xFF, 0xFE]),
        (utf16(text, u16::to_be_bytes), &[0xFE, 0xFF]),
    ];
    for (bytes, mark) in forms {
        assert_eq!(decode_text(&bytes).unwrap(), text);
        assert_eq!(decode_text(&[mark, &bytes].concat()).unwrap(), text);
    }
    assert!(decode_text(&[0xFF, 0xFE, 65, 0, 0, 0]).is_err());
}

#[test]
fn an_ambiguous_text_is_not_taken_for_utf16() {
    let damaged: [&[u8]; 6] =
        [&[0x4E, 0, 0x4E, 0xBA], &[0, 0x4E, 0xBA, 0x4E], b"abc\0defg", b"abc\0def", b"a\0b\0", b"\xFFabc"];
    for bytes in damaged {
        assert!(decode_text(bytes).is_err(), "{bytes:?}");
    }
}

#[test]
fn texts_in_every_language_keep_their_characters() {
    for text in ["Привіт, світе!", "一人", "🎧", "Chapter One 🎧 一人"] {
        assert_eq!(decode_text(text.as_bytes()).unwrap(), text);
        for (bytes, mark) in
            [(utf16(text, u16::to_le_bytes), [0xFF, 0xFE]), (utf16(text, u16::to_be_bytes), [0xFE, 0xFF])]
        {
            assert_eq!(decode_text(&[&mark, bytes.as_slice()].concat()).unwrap(), text);
            assert_eq!(decode_text(&bytes).ok().as_deref(), Some(text).filter(|text| text.starts_with("Chapter")));
        }
    }
}

#[test]
fn a_number_without_text_does_not_join_the_next_part() {
    let transcript = parse("1.\n\n{unspoken}\nsilent\n{endunspoken}\n\nend");
    assert_eq!(unspoken(&transcript), ["silent"]);
}

#[test]
fn links_are_spoken() {
    let source = "[A][1] and [B][2]\n\n[1]\n\n[1][]\n\n[1]: https://a.com\n[2]: https://b.com";
    assert_eq!(unspoken(&parse(source)), ["1"]);
    let transcript = parse("[abc\ndef](https://example.com)\nend");
    assert_eq!(transcript.document.projection().text(), "abc\ndef\nend");
    assert!(transcript.unspoken.is_empty());
}

#[test]
fn several_brackets_in_a_line_are_not_spoken() {
    assert_eq!(unspoken(&parse("[Music] [Applause]\n\nsaid\n\n[a [b] c]")), ["[Music] [Applause]", "[a [b] c]"]);
    assert!(parse("[one] said [two]\n\n[]").unspoken.is_empty());
}

#[test]
fn an_unspoken_part_can_lie_inside_code() {
    let transcript = parse("`One\n{unspoken}\nsilent\n{endunspoken}\nTwo`");
    assert_eq!(transcript.document.projection().text(), "One\nsilent\nTwo");
    assert_eq!(unspoken(&transcript), ["silent"]);
}

#[test]
fn a_bracket_does_not_end_a_marked_part() {
    let marked = parse("{unspoken}\nend]\n[open\nclosed]\nstill silent\n{endunspoken}\nspoken");
    assert_eq!(unspoken(&marked), ["end]\n[open\nclosed]\nstill silent"]);
}

#[test]
fn places_are_right_after_a_definition_that_was_set_apart() {
    let transcript = parse("[page][1]\n\n[Anna]: Yes\n[1]: https://x.y\n{unspoken}\nsilent\n{endunspoken}\nend");
    assert_eq!(unspoken(&transcript), ["silent"]);
}

#[test]
fn a_name_over_two_lines_opens_no_part() {
    let transcript = parse("[two\nlines]: Yes");
    assert_eq!(transcript.document.projection().text(), "[two\nlines]: Yes");
    assert!(transcript.unspoken.is_empty());
}

#[test]
fn a_number_alone_can_be_unspoken() {
    let transcript = parse("{unspoken}\n1.\n{endunspoken}\n\nhello");
    assert_eq!(transcript.document.projection().text(), "1. \nhello");
    assert_eq!(unspoken(&transcript), ["1. "]);
    assert!(parse("1.\n\nhello").unspoken.is_empty());
}

#[test]
fn a_text_is_shown_without_its_directives_even_when_something_is_wrong() {
    let shown = |source: &str| crate::text_document(source).projection().text().to_owned();
    // Curly quotes come from a keyboard.
    assert_eq!(shown("{title: “Lesson 1”}\r\n{skip: \"0:05\"}\n\nHello.\n{unspoken}\nWords"), "Hello.\nWords");
    assert_eq!(shown("{skip: \"0:05\"}\nHello.\n\n[Note: see below"), "Hello.\n[Note: see below");
    assert_eq!(shown("{skip: 5}\nHello."), "{skip: 5}\nHello.");
    let source = "# One\n\n[Music]\ntwo";
    assert_eq!(crate::text_document(source), Transcript::parse(source).unwrap().document);
}

#[test]
fn a_mistake_is_told_with_its_line() {
    for (source, line) in [
        ("{title: \"A\"}\r\n{ignore: \"0:20-0:10\"}\r\nText.", 2),
        ("{skip: five}\nText.", 1),
        ("{skip: \"x\"}\nText.", 1),
        ("{title: \"A\"}\n\nOne.\n\n{unspoken}\nTwo.\n", 5),
        ("One.\n[Two\nthree.\n", 2),
        ("{unspoken}\nOne.\n{endunspoken}\nTwo.\n{static}\nThree.", 5),
    ] {
        let error = Transcript::parse(source).unwrap_err().to_string();
        assert!(error.starts_with(&format!("line {line}: ")), "{source}: {error}");
    }
}
