use serde_json::json;

use crate::{Pack, voices};

const REVISION: &str = "0123456789012345678901234567890123456789";

fn parse(id: &str, revision: &str, files: &[(&str, u64)]) -> Result<Pack, String> {
    let files: Vec<_> =
        files.iter().map(|(path, size)| json!({ "path": path, "size": size, "sha256": "0".repeat(64) })).collect();
    let manifest = json!({ "id": id, "version": "one", "repository": "ghotriw/koro-phonon", "revision": revision,
        "unpacked": 0, "files": files });
    Pack::parse(&manifest.to_string())
}

#[test]
fn the_manifests_of_all_systems_are_right() {
    assert_eq!(Pack::all().iter().map(|pack| pack.id.as_str()).collect::<Vec<_>>(), ["phonon", "aligner"]);
    let read = |name: &str| {
        let folder = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("manifests");
        Pack::parse(&std::fs::read_to_string(folder.join(name)).unwrap()).unwrap()
    };
    for model in ["phonon", "aligner"] {
        let (apple, cpu) = (read(&format!("{model}-apple.json")), read(&format!("{model}-cpu.json")));
        assert_eq!((apple.id.as_str(), cpu.id.as_str()), (model, model));
        // Or audio made on one system would be outdated on the other.
        assert_eq!(apple.version, cpu.version);
    }
    let offered = voices(&[read("phonon-apple.json")]);
    assert_eq!(offered.len(), 30);
    assert_eq!(offered, voices(&[read("phonon-cpu.json")]));
}

#[test]
fn a_manifest_tells_the_size() {
    assert_eq!(parse("phonon", REVISION, &[("a/b.bin", 10), ("c.json", 5)]).unwrap().size(), 15);
}

#[test]
fn paths_that_lead_out_of_the_folder_are_refused() {
    for path in ["../x", "/abs", "a/../b", "", "a//b", "a/./b", "a\\b", ".installed"] {
        assert!(parse("phonon", REVISION, &[(path, 1)]).is_err(), "{path}");
    }
    for id in ["", "..", "a/b", ".loading"] {
        assert!(parse(id, REVISION, &[("a", 1)]).is_err(), "{id}");
    }
}

#[test]
fn a_manifest_with_mistakes_is_refused() {
    assert!(parse("phonon", REVISION, &[("a", 1), ("a", 2)]).is_err(), "a path twice");
    assert!(parse("phonon", REVISION, &[("a", 0)]).is_err(), "an empty file");
    assert!(parse("phonon", REVISION, &[]).is_err(), "no file");
    assert!(parse("phonon", "abc", &[("a", 1)]).is_err(), "a short commit");
    assert!(parse("phonon", &"g".repeat(40), &[("a", 1)]).is_err(), "no commit");
}

#[test]
fn an_address_has_no_spaces_and_marks() {
    let pack = parse("phonon", REVISION, &[("dir with space/a#b?é.bin", 1)]).unwrap();
    let address = "https://huggingface.co/ghotriw/koro-phonon/resolve/0123456789012345678901234567890123456789/\
                   dir%20with%20space/a%23b%3F%C3%A9.bin";
    assert_eq!(pack.url(&pack.files[0]), address);
}
