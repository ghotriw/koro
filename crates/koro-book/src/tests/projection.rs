use std::collections::BTreeMap;

use super::fixtures::*;
use crate::projection::list_number;
use crate::*;

fn name(value: impl std::fmt::Debug) -> String {
    let name = format!("{value:?}");
    name[..1].to_lowercase() + &name[1..]
}

fn line(path: &[u32], kind: String, range: Utf16Range) -> String {
    let path: Vec<String> = path.iter().map(u32::to_string).collect();
    format!("{} {kind} [{},{})", path.join("."), range.location, range.end())
}

/// A line for each range, so a whole traversal reads as a table.
fn blocks(projection: &TextProjection) -> Vec<String> {
    projection.blocks().iter().map(|block| line(&block.path, name(block.kind), block.range)).collect()
}

fn inlines(projection: &TextProjection) -> Vec<String> {
    let inline = |inline: &InlineRange| {
        let marks = [(inline.marks.emphasis, " emphasis"), (inline.marks.strong, " strong")];
        let marks: String = marks.into_iter().filter(|(set, _)| *set).map(|(_, name)| name).collect();
        line(&inline.path, name(inline.kind), inline.range) + &marks
    };
    projection.inlines().iter().map(inline).collect()
}

fn anchors(projection: &TextProjection) -> Vec<(&str, u32)> {
    projection.anchors().iter().map(|(id, offset)| (id.as_str(), *offset)).collect()
}

fn slice(text: &str, location: usize, length: usize) -> Option<String> {
    let units: Vec<u16> = text.encode_utf16().collect();
    String::from_utf16(units.get(location..location + length)?).ok()
}

#[test]
fn the_example_of_the_specification() {
    let main = dawn().projection();
    assert_eq!(main.text(), "Dawn\n🌅 Bonjour!¹");
    assert_eq!(blocks(&main), ["0 heading [0,4)", "1 paragraph [5,17)"]);
    assert_eq!(
        inlines(&main),
        ["0.0 text [0,4)", "1.0 text [5,8)", "1.1 text [8,15) emphasis", "1.2 text [15,16)", "1.3 noteRef [16,17)"]
    );
    assert_eq!(anchors(&main), [("opening", 0)]);
    assert_eq!(slice(main.text(), 8, 7).unwrap(), "Bonjour");
    assert_eq!(slice(main.text(), 16, 1).unwrap(), "¹");

    let note = dawn().note_projection("n1").unwrap();
    assert_eq!(note.text(), "A greeting.");
    assert_eq!(blocks(&note), ["0 paragraph [0,11)"]);
    assert_eq!(dawn().scopes(), [TextScope::Main, TextScope::Note("n1".into())]);
}

#[test]
fn surrogate_pairs_count_two_units_and_flags_and_families_more() {
    let p = surrogate_pairs().projection();
    assert_eq!(p.text(), "a😀𝒳🇺🇦👨‍👩‍👧\nx😀y");
    assert_eq!(blocks(&p), ["0 paragraph [0,17)", "1 paragraph [18,22)"]);
    assert_eq!(
        inlines(&p),
        ["0.0 text [0,3)", "0.1 text [3,5)", "0.2 text [5,9)", "0.3 text [9,17)", "1.0 text [18,22)"]
    );
    assert_eq!(slice(p.text(), 9, 8).unwrap(), "👨‍👩‍👧");
    assert_eq!(slice(p.text(), 2, 1), None);
}

#[test]
fn combining_marks_are_never_composed() {
    let p = combining().projection();
    assert_eq!(p.text(), "e\u{301} n\u{303}\n\u{E9}");
    assert_eq!(blocks(&p), ["0 paragraph [0,5)", "1 paragraph [6,7)"]);
    assert_eq!(inlines(&p), ["0.0 text [0,1)", "0.1 text [1,2)", "0.2 text [2,3)", "0.3 text [3,5)", "1.0 text [6,7)"]);
    let composed = document(vec![para("\u{E9}")]).projection();
    let decomposed = document(vec![para("e\u{301}")]).projection();
    assert_ne!(composed.text_hash(), decomposed.text_hash());
    assert_eq!((composed.length(), decomposed.length()), (1, 2));
}

#[test]
fn right_to_left_text_keeps_its_logical_order() {
    let p = rtl().projection();
    assert_eq!(p.text(), "שלום עולם\nمرحبا\nabc שלום def");
    assert_eq!(blocks(&p), ["0 paragraph [0,9)", "1 paragraph [10,15)", "2 paragraph [16,28)"]);
    assert_eq!(
        inlines(&p),
        ["0.0 text [0,9)", "1.0 text [10,15)", "2.0 text [16,20)", "2.1 text [20,24) strong", "2.2 text [24,28)"]
    );
    assert_eq!(anchors(&p), [("he", 0)]);
}

#[test]
fn white_space_is_kept_as_it_is() {
    let p = whitespace().projection();
    assert_eq!(p.text(), "  lead \tx  \n\u{A0}nb\u{AD}sp\u{200B}\na\r\nb");
    assert_eq!(blocks(&p), ["0 paragraph [0,11)", "1 paragraph [12,19)", "2 paragraph [20,24)"]);
    assert_eq!(
        inlines(&p),
        [
            "0.0 text [0,6)",
            "0.1 text [6,8)",
            "0.2 text [8,9)",
            "0.3 text [9,11)",
            "1.0 text [12,19)",
            "2.0 text [20,24)"
        ]
    );
}

#[test]
fn markdown_in_a_document_is_literal() {
    let text = "**not bold** `code` # no heading\n- no bullet";
    assert_eq!(document(vec![para(text)]).projection().text(), text);
}

#[test]
fn empty_blocks_still_take_a_separator() {
    let p = empty_blocks().projection();
    assert_eq!(p.text(), "A\n\n\nB\n");
    assert_eq!(
        blocks(&p),
        ["0 paragraph [0,1)", "1 paragraph [2,2)", "2 paragraph [3,3)", "3 paragraph [4,5)", "4 heading [6,6)"]
    );
    assert_eq!(inlines(&p), ["0.0 text [0,1)", "2.0 text [3,3)", "3.0 text [4,5)"]);
    assert_eq!(document(vec![]).projection().text(), "");
    assert_eq!(document(vec![paragraph(vec![])]).projection().text(), "");
}

#[test]
fn the_numbers_of_a_list_are_text_and_begin_at_the_stored_one() {
    let p = ordered_from_three().projection();
    assert_eq!(p.text(), "Intro\n3. x\n4. y\n5. z");
    assert_eq!(
        blocks(&p),
        [
            "0 paragraph [0,5)",
            "1 list [6,20)",
            "1.0 listItem [6,10)",
            "1.0.0 paragraph [6,10)",
            "1.1 listItem [11,15)",
            "1.1.0 paragraph [11,15)",
            "1.2 listItem [16,20)",
            "1.2.0 paragraph [16,20)"
        ]
    );
    assert_eq!(
        inlines(&p),
        [
            "0.0 text [0,5)",
            "1.0 listLabel [6,9)",
            "1.0.0.0 text [9,10)",
            "1.1 listLabel [11,14)",
            "1.1.0.0 text [14,15)",
            "1.2 listLabel [16,19)",
            "1.2.0.0 text [19,20)"
        ]
    );
    assert_eq!(anchors(&p), [("second", 11)]);
}

#[test]
fn labels_grow_with_their_digits() {
    let p = two_digit_numbers().projection();
    assert_eq!(p.text(), "9. a\n10. b\n11. c");
    assert_eq!(
        blocks(&p),
        [
            "0 list [0,16)",
            "0.0 listItem [0,4)",
            "0.0.0 paragraph [0,4)",
            "0.1 listItem [5,10)",
            "0.1.0 paragraph [5,10)",
            "0.2 listItem [11,16)",
            "0.2.0 paragraph [11,16)"
        ]
    );
}

#[test]
fn bullets_give_no_text() {
    assert_eq!(unordered_list().projection().text(), "a\nb");
}

#[test]
fn nested_lists_count_on_their_own() {
    let p = nested_lists().projection();
    assert_eq!(p.text(), "1. one\n1. a\n2. b\n2. two\nu");
    assert_eq!(
        blocks(&p),
        [
            "0 list [0,25)",
            "0.0 listItem [0,16)",
            "0.0.0 paragraph [0,6)",
            "0.0.1 list [7,16)",
            "0.0.1.0 listItem [7,11)",
            "0.0.1.0.0 paragraph [7,11)",
            "0.0.1.1 listItem [12,16)",
            "0.0.1.1.0 paragraph [12,16)",
            "0.1 listItem [17,25)",
            "0.1.0 paragraph [17,23)",
            "0.1.1 list [24,25)",
            "0.1.1.0 listItem [24,25)",
            "0.1.1.0.0 paragraph [24,25)"
        ]
    );
    assert_eq!(
        inlines(&p),
        [
            "0.0 listLabel [0,3)",
            "0.0.0.0 text [3,6)",
            "0.0.1.0 listLabel [7,10)",
            "0.0.1.0.0.0 text [10,11)",
            "0.0.1.1 listLabel [12,15)",
            "0.0.1.1.0.0 text [15,16)",
            "0.1 listLabel [17,20)",
            "0.1.0.0 text [20,23)",
            "0.1.1.0.0.0 text [24,25)"
        ]
    );
}

#[test]
fn labels_of_nested_items_lead_their_first_block_together() {
    let p = stacked_labels().projection();
    assert_eq!(p.text(), "5. 1. x");
    assert_eq!(
        blocks(&p),
        [
            "0 list [0,7)",
            "0.0 listItem [0,7)",
            "0.0.0 list [0,7)",
            "0.0.0.0 listItem [0,7)",
            "0.0.0.0.0 paragraph [0,7)"
        ]
    );
    assert_eq!(inlines(&p)[..2], ["0.0 listLabel [0,3)", "0.0.0.0 listLabel [3,6)"]);
}

#[test]
fn an_item_without_text_has_no_label_and_keeps_its_number() {
    let p = item_without_text().projection();
    assert_eq!(p.text(), "1. a\n3. c");
    assert_eq!(
        blocks(&p),
        [
            "0 list [0,9)",
            "0.0 listItem [0,4)",
            "0.0.0 paragraph [0,4)",
            "0.1 listItem [4,4)",
            "0.2 listItem [5,9)",
            "0.2.0 paragraph [5,9)"
        ]
    );
}

#[test]
fn repeated_references_share_a_note_and_give_their_labels_once() {
    let document = repeated_note_refs();
    let main = document.projection();
    assert_eq!(main.text(), "Text¹ and again¹ then [2].²");
    assert_eq!(
        inlines(&main),
        [
            "0.0 text [0,4)",
            "0.1 noteRef [4,5)",
            "0.2 text [5,15)",
            "0.3 noteRef [15,16)",
            "0.4 text [16,22)",
            "0.5 noteRef [22,25)",
            "0.6 text [25,26)",
            "0.7 noteRef [26,27)"
        ]
    );
    assert_eq!(document.note_projection("n1").unwrap().text(), "First note.");
    let second = document.note_projection("n2").unwrap();
    assert_eq!(second.text(), "one\ntwo");
    // An anchor belongs to the scope that holds it.
    assert_eq!(anchors(&second), [("n2b", 4)]);
    assert!(main.anchors().is_empty());
    assert_eq!(document.scopes().len(), 3);
}

#[test]
fn a_note_that_is_not_there_is_an_error() {
    assert_eq!(dawn().note_projection("zz"), Err(ProjectionError::MissingNote("zz".into())));
}

#[test]
fn a_chapter_of_one_image_has_no_text_and_can_be_found() {
    let p = image_only().projection();
    assert_eq!(p.text(), "");
    assert_eq!(blocks(&p), ["0 image [0,0)"]);
    assert!(p.inlines().is_empty());
    assert_eq!(anchors(&p), [("map", 0)]);
    assert_eq!(p.text_hash(), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
}

#[test]
fn objects_lie_at_the_current_offset_and_add_no_separator() {
    let p = objects_between_text().projection();
    assert_eq!(p.text(), "A\nB\nC");
    assert_eq!(
        blocks(&p),
        ["0 paragraph [0,1)", "1 image [1,1)", "2 paragraph [2,3)", "3 sceneBreak [3,3)", "4 paragraph [4,5)"]
    );
    assert_eq!(anchors(&p), [("b", 2), ("pic", 1), ("sb", 3)]);
}

#[test]
fn containers_span_the_text_inside_them() {
    let p = quotations().projection();
    assert_eq!(p.text(), "Title\nq1\nq2\nend");
    assert_eq!(
        blocks(&p),
        [
            "0 heading [0,5)",
            "1 quotation [6,11)",
            "1.0 paragraph [6,8)",
            "1.1 paragraph [9,11)",
            "2 quotation [11,11)",
            "3 paragraph [12,15)"
        ]
    );
    assert_eq!(anchors(&p), [("q", 6)]);
}

#[test]
fn links_span_their_runs_and_a_hard_break_is_one_line_feed() {
    let p = link_and_break().projection();
    assert_eq!(p.text(), "Go to site now\nx\nnext");
    assert_eq!(blocks(&p), ["0 paragraph [0,16)", "1 paragraph [17,21)"]);
    assert_eq!(
        inlines(&p),
        [
            "0.0 text [0,6)",
            "0.1 link [6,14)",
            "0.1.0 text [6,10) strong",
            "0.1.1 text [10,14)",
            "0.2 hardBreak [14,15)",
            "0.3 text [15,16)",
            "1.0 text [17,21)"
        ]
    );
}

#[test]
fn a_repeated_anchor_belongs_to_the_first_node() {
    let document = document(vec![at("x", para("a")), at("x", para("b"))]);
    assert_eq!(anchors(&document.projection()), [("x", 0)]);
    assert_eq!(document.issues(), [DocumentIssue::DuplicateAnchor("x".into())]);
}

#[test]
fn inline_anchors_have_an_empty_range_and_an_offset() {
    let p = inline_anchors().projection();
    assert_eq!(p.text(), "Go on\nquoted\n");
    let found: Vec<_> = inlines(&p).into_iter().filter(|line| line.contains("anchor")).collect();
    assert_eq!(found, ["0.1 anchor [3,3)", "1.0.0 anchor [6,6)", "2.0 anchor [13,13)", "2.1 anchor [13,13)"]);
    // "p" and "q" are first the anchors of blocks.
    assert_eq!(anchors(&p), [("mid", 3), ("p", 0), ("q", 6), ("tail", 13)]);
    let repeated = ["q", "p"].map(|id| DocumentIssue::DuplicateAnchor(id.into()));
    assert_eq!(inline_anchors().issues(), repeated);
}

/// The projection of a document passes the checks for one made from parts.
#[test]
fn every_range_lies_inside_the_text_and_its_container() {
    for document in all() {
        for scope in document.scopes() {
            let p = document.projection_of(&scope).unwrap();
            let again = TextProjection::from_parts(
                scope,
                p.text().into(),
                p.blocks().to_vec(),
                p.inlines().to_vec(),
                p.anchors().clone(),
            );
            assert_eq!(again.unwrap(), p);
        }
    }
}

#[test]
fn equal_texts_have_equal_hashes() {
    let a = document(vec![para("same")]).projection();
    let b = document(vec![paragraph(vec![marked("sa", "s"), marked("me", "e")])]).projection();
    let c = document(vec![para("Same")]).projection();
    assert_eq!(a.identity(), b.identity());
    assert_ne!(a.identity(), c.identity());
}

#[test]
fn letters_and_roman_numbers() {
    use ListStyle::*;
    assert_eq!(list_styles().projection().text(), "a. x\nb. y\nIV. x\nV. y\nVI. z");
    for (number, style, expected) in [
        (26, LowerAlpha, "z"),
        (27, LowerAlpha, "aa"),
        (52, UpperAlpha, "AZ"),
        (1994, LowerRoman, "mcmxciv"),
        (3999, UpperRoman, "MMMCMXCIX"),
        // Those a style cannot show.
        (0, LowerAlpha, "0"),
        (-2, UpperRoman, "-2"),
        (4000, LowerRoman, "4000"),
    ] {
        assert_eq!(list_number(number, style), expected);
    }
}

#[test]
fn a_list_that_starts_at_the_largest_number_is_projected() {
    let document =
        document(vec![numbered(Some(i64::MAX), vec![item(vec![para("first")]), item(vec![para("second")])])]);
    assert!(document.projection().text().starts_with("9223372036854775807. first\n"));
}

// A projection from parts

fn block(path: &[u32], kind: BlockKind, location: u32, length: u32) -> BlockRange {
    BlockRange { path: path.into(), kind, range: Utf16Range::new(location, length), anchor: None }
}

fn text_at(location: u32, length: u32) -> InlineRange {
    let range = Utf16Range::new(location, length);
    InlineRange { path: vec![0, 0], kind: InlineKind::Text, range, marks: Marks::default() }
}

fn parts(
    text: &str,
    blocks: Vec<BlockRange>,
    inlines: Vec<InlineRange>,
    anchor: Option<u32>,
) -> Result<TextProjection, ProjectionError> {
    let anchors: BTreeMap<_, _> = anchor.map(|offset| ("a".into(), offset)).into_iter().collect();
    TextProjection::from_parts(TextScope::Main, text.into(), blocks, inlines, anchors)
}

#[test]
fn parts_can_nest_and_touch() {
    use BlockKind::*;
    let nested = vec![
        block(&[0], Quotation, 0, 5),
        block(&[0, 0], List, 0, 5),
        block(&[0, 0, 0], ListItem, 0, 2),
        block(&[0, 0, 0, 0], Paragraph, 0, 2),
        block(&[0, 0, 1], ListItem, 3, 2),
        block(&[0, 0, 1, 0], Paragraph, 3, 2),
    ];
    assert_eq!(parts("ab\ncd", nested, vec![], None).unwrap().blocks().len(), 6);
    let touching = vec![
        block(&[0], Paragraph, 0, 2),
        block(&[1], Image, 2, 0),
        block(&[2], Paragraph, 3, 2),
        block(&[3], SceneBreak, 5, 0),
    ];
    assert!(parts("ab\ncd", touching, vec![], None).is_ok());
    assert_eq!(
        parts("Dawn\n🌅", vec![], vec![], None).unwrap().identity(),
        document(vec![para("Dawn"), para("🌅")]).projection().identity()
    );
}

#[test]
fn parts_outside_the_text_are_refused() {
    let refused = Err(ProjectionError::RangeOutOfBounds);
    assert_eq!(parts("abc", vec![block(&[0], BlockKind::Paragraph, 0, 4)], vec![], None), refused);
    assert_eq!(parts("abc", vec![], vec![], Some(4)), refused);
    assert_eq!(parts("abc", vec![], vec![text_at(1, u32::MAX)], None), refused);
}

#[test]
fn parts_that_end_inside_a_character_are_refused() {
    let refused = Err(ProjectionError::RangeSplitsScalar);
    assert_eq!(parts("a🌅b", vec![block(&[0], BlockKind::Paragraph, 0, 2)], vec![], None), refused);
    assert_eq!(parts("a🌅b", vec![], vec![text_at(2, 2)], None), refused);
    assert_eq!(parts("a🌅b", vec![], vec![], Some(2)), refused);
    // Between a letter and its accent is allowed.
    assert!(parts("e\u{301}x", vec![], vec![text_at(1, 2)], None).is_ok());
}

#[test]
fn parts_that_overlap_are_refused() {
    use BlockKind::*;
    for (first, second) in [
        (block(&[0], Paragraph, 0, 4), block(&[1], Paragraph, 2, 4)),
        (block(&[0], Paragraph, 0, 6), block(&[1], Paragraph, 1, 2)),
        (block(&[0], Paragraph, 0, 3), block(&[1], Heading, 0, 3)),
    ] {
        assert_eq!(parts("abcdef", vec![first, second], vec![], None), Err(ProjectionError::BlocksOverlap));
    }
}

#[test]
fn a_part_outside_its_container_is_refused() {
    use BlockKind::*;
    for blocks in [
        vec![block(&[0], Quotation, 0, 3), block(&[0, 0], Paragraph, 2, 3)],
        // An empty container around a text.
        vec![block(&[0], Quotation, 0, 0), block(&[0, 0], Paragraph, 0, 3)],
    ] {
        assert_eq!(parts("abcdef", blocks, vec![], None), Err(ProjectionError::BlockOutsideContainer));
    }
}

// Edits

#[test]
fn an_edit_maps_the_ranges_around_it() {
    let [old, new] = ["one two three", "one 2 three"].map(|text| document(vec![para(text)]).projection());
    let edit = TextEdit::between(&old, &new);
    let range = Utf16Range::new;
    assert_eq!(edit.from, old.identity());
    assert_eq!(edit.map(range(0, 3)), Some(range(0, 3)));
    assert_eq!(edit.map(range(8, 5)), Some(range(6, 5)));
    assert_eq!(edit.map(range(4, 3)), None);
}

#[test]
fn an_edit_of_repeated_text_does_not_count_it_twice() {
    let [old, new] = ["aaaa", "aa"].map(|text| document(vec![para(text)]).projection());
    let edit = TextEdit::between(&old, &new);
    assert_eq!((edit.prefix, edit.suffix), (2, 0));
    assert_eq!(edit.map(Utf16Range::new(2, 2)), None);
}

fn edit(old: &str, new: &str) -> TextEdit {
    let [old, new] = [old, new].map(|text| document(vec![para(text)]).projection());
    TextEdit::between(&old, &new)
}

#[test]
fn text_put_beside_a_range_does_not_touch_it() {
    let range = Utf16Range::new;
    // Before and after "note".
    assert_eq!(edit("a note b", "a big note b").map(range(2, 4)), Some(range(6, 4)));
    assert_eq!(edit("a note b", "a note, b").map(range(2, 4)), Some(range(2, 4)));
    assert_eq!(edit("a note b", "a noXte b").map(range(2, 4)), None);
}

#[test]
fn an_edit_can_remove_everything_or_nothing() {
    let range = Utf16Range::new;
    assert_eq!(edit("all of it", "").map(range(0, 3)), None);
    assert_eq!(edit("", "new").map(range(0, 0)), Some(range(0, 0)));
    let [old, new] = ["one two", "one **two**"].map(|source| markdown_document(source).projection());
    assert_eq!(old.identity(), new.identity());
    assert_eq!(TextEdit::between(&old, &new).map(range(4, 3)), Some(range(4, 3)));
}

#[test]
fn an_edit_never_cuts_a_character() {
    let range = Utf16Range::new;
    // The first two share their first half, the others their second.
    for (old, new) in [("a😀b", "a😁b"), ("a😀b", "a🈀b")] {
        let edit = edit(old, new);
        assert_eq!((edit.prefix, edit.suffix), (1, 1), "{old} {new}");
        assert_eq!(edit.map(range(1, 2)), None);
        assert_eq!(edit.map(range(3, 1)), Some(range(3, 1)));
    }
    let edit = edit("e\u{301} x", "e x");
    assert_eq!(edit.map(range(0, 2)), None);
    assert_eq!(edit.map(range(3, 1)), Some(range(2, 1)));
}

/// What lies between two changes counts as changed: a note there is found again by its words, in the library.
#[test]
fn several_changes_are_one() {
    let edit = edit("one two three four five", "1 two three four 5");
    let range = Utf16Range::new;
    assert_eq!(edit.map(range(4, 3)), None);
    assert_eq!((edit.prefix, edit.suffix), (0, 0));
}
