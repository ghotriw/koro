use super::fixtures::*;
use crate::*;

fn json(document: &ChapterDocument) -> String {
    String::from_utf8(document.to_json()).unwrap()
}

#[test]
fn a_round_trip_keeps_text_ranges_and_anchors() {
    for document in all() {
        let bytes = document.to_json();
        let decoded = ChapterDocument::from_json(&bytes).unwrap();
        assert_eq!(decoded, document);
        assert_eq!(decoded.to_json(), bytes);
        for scope in document.scopes() {
            assert_eq!(decoded.projection_of(&scope), document.projection_of(&scope));
        }
    }
}

#[test]
fn the_example_of_the_specification_is_read() {
    let decoded = ChapterDocument::from_json(DAWN_JSON.as_bytes()).unwrap();
    assert_eq!(decoded, dawn());
    assert_eq!(decoded.projection().text(), "Dawn\n🌅 Bonjour!¹");
}

#[test]
fn the_bytes_are_sorted_and_compact() {
    let expected = concat!(
        r#"{"blocks":[{"anchor":"opening","inlines":[{"text":"Dawn"}],"kind":"heading","level":1},"#,
        r#"{"inlines":[{"text":"🌅 "},{"language":"fr","marks":["emphasis"],"text":"Bonjour"},{"text":"!"},"#,
        r#"{"kind":"noteRef","label":"¹","target":"n1"}],"kind":"paragraph"}],"language":"en","#,
        r#""notes":{"n1":[{"inlines":[{"text":"A greeting."}],"kind":"paragraph"}]},"version":1}"#
    );
    assert_eq!(json(&dawn()), expected);
}

#[test]
fn every_object_has_its_keys_in_order() {
    // A generic value sorts its keys, so writing it again shows whether they were sorted.
    for document in all() {
        let value: serde_json::Value = serde_json::from_slice(&document.to_json()).unwrap();
        assert_eq!(value.to_string(), json(&document));
    }
}

#[test]
fn marks_are_written_in_one_order() {
    assert!(json(&document(vec![paragraph(vec![marked("x", "se")])])).contains(r#""marks":["emphasis","strong"]"#));
}

#[test]
fn a_list_stores_its_start_and_kind_and_no_labels() {
    let ordered = json(&ordered_from_three());
    assert!(ordered.contains(r#""ordered":true,"start":3"#) && !ordered.contains("3. "));
    let plain = json(&unordered_list());
    assert!(plain.contains(r#""ordered":false"#) && !plain.contains(r#""start""#));
}

#[test]
fn a_style_is_stored_only_when_it_is_not_decimal() {
    let styled = json(&list_styles());
    assert!(styled.contains(r#""style":"lowerAlpha""#) && styled.contains(r#""style":"upperRoman""#));
    assert!(!json(&ordered_from_three()).contains(r#""style""#));
}

#[test]
fn targets_keep_their_shape() {
    let document = document(vec![paragraph(vec![
        local("¹", "n1"),
        qualified("[2]", "notes", "fn2"),
        link(LinkTarget::Anchor("here".into()), "a"),
        link(entry("ch2", None), "b"),
        link(entry("ch2", Some("x")), "c"),
        link(external("https://example.com/?a=1&b=2"), "d"),
    ])]);
    let written = json(&document);
    assert!(written.contains(r#""target":"n1""#));
    assert!(written.contains(r#""target":{"anchor":"fn2","entry":"notes"}"#));
    assert_eq!(ChapterDocument::from_json(written.as_bytes()).unwrap(), document);
}

#[test]
fn a_document_of_another_version_is_refused_before_its_fields_are_read() {
    for (json, version) in [(r#"{"version":2,"blocks":[{"kind":"table"}]}"#, 2), (r#"{"version":0,"blocks":[]}"#, 0)] {
        let error = ChapterDocument::from_json(json.as_bytes()).unwrap_err();
        assert!(matches!(error, DocumentError::UnsupportedVersion(found) if found == version));
    }
}

#[test]
fn malformed_documents_fail() {
    for json in [
        r#"{"blocks":[]}"#,
        r#"{"version":1}"#,
        r#"{"version":1,"blocks":[{"kind":"table"}]}"#,
        r#"{"version":1,"blocks":[{"kind":"heading","level":7,"inlines":[]}]}"#,
        r#"{"version":1,"blocks":[{"kind":"paragraph","inlines":[{"kind":"emoji"}]}]}"#,
        r#"{"version":1,"blocks":[{"kind":"paragraph","inlines":[{"text":"a","marks":["blink"]}]}]}"#,
        r#"{"version":1,"blocks":[{"kind":"paragraph","inlines":[{"kind":"noteRef","label":"1","target":{"entry":"x"}}]}]}"#,
    ] {
        assert!(matches!(ChapterDocument::from_json(json.as_bytes()), Err(DocumentError::Malformed(_))), "{json}");
    }
}

#[test]
fn notes_can_be_left_out() {
    assert_eq!(ChapterDocument::from_json(br#"{"version":1,"blocks":[]}"#).unwrap(), document(vec![]));
}

#[test]
fn issues_name_structural_problems_and_do_not_stop_the_projection() {
    let broken = with_notes(
        vec![
            at("x", paragraph(vec![t("a"), local("¹", "gone")])),
            Content::Heading { level: 9, inlines: vec![] }.into(),
            numbered(None, vec![ListItem { anchor: Some("x".into()), ..item(vec![para("i")]) }]),
        ],
        vec![("n", vec![at("x", para("n"))])],
    );
    use DocumentIssue::*;
    assert_eq!(broken.issues(), [MissingNote("gone".into()), InvalidHeadingLevel(9), DuplicateAnchor("x".into())]);
    assert_eq!(broken.projection().text(), "a¹\n\n1. i");
    assert!(
        all().iter().filter(|document| **document != inline_anchors()).all(|document| document.issues().is_empty())
    );
}

#[test]
fn identifiers_outside_ascii_are_reported() {
    let document = with_notes(
        vec![at("caf\u{E9}", para("a")), paragraph(vec![anchor("ok"), t("b")])],
        vec![("n\u{301}", vec![para("n")])],
    );
    let expected = ["caf\u{E9}", "n\u{301}"].map(|id| DocumentIssue::NonAsciiIdentifier(id.into()));
    assert_eq!(document.issues(), expected);
}

/// The deepest document an import can make, on a thread as small as those of a phone.
#[test]
fn a_deep_document_needs_no_large_stack() {
    let work = || {
        let mut block = para("deep");
        for _ in 0..256 {
            block = quotation(vec![block]);
        }
        let deep = document(vec![block]);
        assert_eq!(deep.projection().text(), "deep");
        let read = ChapterDocument::from_json(&deep.to_json()).unwrap();
        assert_eq!(read.projection().text(), "deep");
    };
    std::thread::Builder::new().stack_size(512 << 10).spawn(work).unwrap().join().unwrap();
}

#[test]
fn a_document_that_nests_without_end_is_refused() {
    let json = format!(r#"{{"version":1,"blocks":{}"#, r#"[{"kind":"quotation","blocks":"#.repeat(100_000));
    assert!(matches!(ChapterDocument::from_json(json.as_bytes()), Err(DocumentError::Malformed(_))));
}
