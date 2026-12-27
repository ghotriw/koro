use super::*;

fn slice(text: &ReadingText, start: u32, end: u32) -> String {
    let units: Vec<u16> = text.text.encode_utf16().collect();
    String::from_utf16(&units[start as usize..end as usize]).unwrap()
}

fn read(markdown: &str) -> ReadingText {
    let library = library();
    let entry = library.new_entry(library.new_folder("Mine", None), markdown);
    library.open_entry(entry, OpeningPlace::Saved).unwrap().text
}

#[test]
fn a_book_is_one_text_of_its_primary_chapters() {
    let library = library();
    let book = library.import(None).unwrap().folder;
    let chapters = library.entries(book).unwrap();
    let OpenText { text, images, .. } = library.open_book(book, OpeningPlace::Saved).unwrap();
    let texts: Vec<_> =
        chapters[..2].iter().map(|c| library.document(c.id).unwrap().projection().text().to_owned()).collect();
    assert_eq!(text.text, texts.join("\n"));
    assert_eq!(text.chapters.len(), 2);
    for (shown, chapter) in text.chapters.iter().zip(&chapters) {
        assert_eq!((shown.entry, shown.end - shown.start), (chapter.id, chapter.text_length));
        assert_eq!(shown.text.as_ref(), Some(&chapter.text));
        let first = &text.blocks[shown.first_block as usize];
        assert_eq!((first.start, &first.kind), (shown.start, &ReadingBlockKind::Heading { level: 1 }));
    }
    let image = text.blocks.iter().find(|block| matches!(block.kind, ReadingBlockKind::Image { .. })).unwrap();
    let ReadingBlockKind::Image { resource, description } = &image.kind else { unreachable!() };
    assert_eq!((image.start, description.as_deref()), (image.end, Some("Map")));
    assert!(images.contains_key(resource));
    let notes: Vec<_> = text.spans.iter().filter(|span| span.kind == SpanKind::NoteReference).collect();
    assert_eq!(notes.iter().map(|span| slice(&text, span.start, span.end)).collect::<Vec<_>>(), ["1", "7"]);

    let auxiliary = chapters[2].id;
    assert_eq!(library.open_entry(auxiliary, OpeningPlace::Saved).unwrap().text.text, "Third.");
    assert!(chapters[0].reads_in_book && !chapters[2].reads_in_book);
}

#[test]
fn a_chapter_that_cannot_be_read_says_so_and_the_others_stay() {
    let library = library();
    let book = library.import(None).unwrap().folder;
    let one = library.entries(book).unwrap()[0].id;
    library.change(|change| Ok(change.execute("DELETE FROM texts WHERE entry_id = ?", [one])?)).unwrap();
    let text = library.open_book(book, OpeningPlace::Saved).unwrap().text;
    assert_eq!(text.blocks[0].kind, ReadingBlockKind::Unreadable);
    assert!(text.chapters[0].text.is_none() && text.chapters[1].text.is_some());
    assert!((text.chapters[0].end, text.chapters[1].start) == (0, 1) && text.text.starts_with("\nTwo\n"));
}

/// A failed read is never "there is no such text".
#[test]
fn a_store_that_cannot_be_read_is_an_error() {
    let library = library();
    let book = library.import(None).unwrap().folder;
    library.change(|change| Ok(change.execute_batch("ALTER TABLE texts RENAME TO lost")?)).unwrap();
    assert!(matches!(library.open_book(book, OpeningPlace::Saved), Err(Error::Database(_))));
}

#[test]
fn blocks_cover_the_text_and_say_what_they_are_in() {
    let text = read(
        "# Title\n\nPlain **bold _both_** 📖\n\n> quote\n>\n> - first\n>\n>   more\n> - second\n\n3. three\n4. four\n\n---\n\nend",
    );
    let shown: Vec<_> = text
        .blocks
        .iter()
        .map(|b| (slice(&text, b.start, b.end), b.quotes, b.lists, b.marker))
        .map(|(text, quotes, lists, marker)| format!("{text}|{quotes}{lists}|{marker:?}"))
        .collect();
    assert_eq!(
        shown,
        [
            "Title|00|None",
            "Plain bold both 📖|00|None",
            "quote|10|None",
            "first|11|Bullet",
            "more|11|None",
            "second|11|Bullet",
            "3. three|01|Number { length: 3 }",
            "4. four|01|Number { length: 3 }",
            "|00|None",
            "end|00|None",
        ]
    );
    assert_eq!(text.blocks[8].kind, ReadingBlockKind::SceneBreak);
    let spans: Vec<_> = text.spans.iter().map(|s| (slice(&text, s.start, s.end), s.kind)).collect();
    assert_eq!(spans, [("bold ".into(), SpanKind::Strong), ("both".into(), SpanKind::StrongEmphasis)]);
    // Only line breaks are between the blocks.
    let gaps: String = text.blocks.windows(2).map(|pair| slice(&text, pair[0].end, pair[1].start)).collect();
    assert!(gaps.chars().all(|character| character == '\n'));
}

#[test]
fn a_list_in_a_list_keeps_the_marker_of_the_inner_one() {
    let text = read("- - inner\n- outer");
    let markers: Vec<_> = text.blocks.iter().map(|block| (block.lists, block.marker)).collect();
    assert_eq!(markers, [(2, Marker::Bullet), (1, Marker::Bullet)]);
    assert!(read("").blocks.is_empty());
}
