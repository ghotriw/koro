use super::epub_builder::*;
use crate::epub::EpubArchive;
use crate::*;

fn error(built: &Built, limits: ImportLimits) -> ImportError {
    built.import_with(limits).err().expect("the import should fail")
}

fn long_book() -> Built {
    Epub::one(&format!("<p>{}</p>", "word ".repeat(2000))).build()
}

#[test]
fn an_entry_that_leaves_the_archive_stops_the_import() {
    for name in ["../evil.txt", "/etc/passwd", "OEBPS/../../escape.xhtml", "a/b/../../../c", "..\\evil", "C:\\x"] {
        let mut epub = Epub::one("<p>Text.</p>");
        epub.files.push((name.into(), b"x".into()));
        let error = error(&epub.build(), ImportLimits::default());
        assert!(matches!(&error, ImportError::UnsafePath(path) if path == name), "{name}: {error}");
    }
}

#[test]
fn a_path_of_the_manifest_that_leaves_the_archive_stops_the_import() {
    let mut epub = Epub::of(&[("../../outside.xhtml", "<p>Text.</p>")]);
    epub.omitted = Some("../../outside.xhtml");
    let error = error(&epub.build(), ImportLimits::default());
    assert!(matches!(error, ImportError::UnsafePath(path) if path == "../../outside.xhtml"));
}

#[test]
fn an_archive_that_is_too_large_is_refused() {
    let small = 4 << 10;
    for limits in [
        ImportLimits { total_bytes: small, ..ImportLimits::default() },
        ImportLimits { entry_bytes: small, ..ImportLimits::default() },
        ImportLimits { entry_count: 2, ..ImportLimits::default() },
    ] {
        assert!(matches!(error(&long_book(), limits), ImportError::ArchiveTooLarge(_)));
    }
}

#[test]
fn bytes_count_when_they_are_read() {
    let book = long_book();
    let mut archive = zip::ZipArchive::new(std::fs::File::open(&book.path).unwrap()).unwrap();
    let declared = (0..archive.len()).map(|index| archive.by_index(index).unwrap().size()).sum();
    let limits = ImportLimits { total_bytes: declared, ..ImportLimits::default() };
    let mut archive = EpubArchive::open(&book.path, limits).unwrap();
    archive.read("OEBPS/a.xhtml").unwrap();
    assert!(matches!(archive.read("OEBPS/a.xhtml"), Err(ImportError::ArchiveTooLarge(_))));
}

#[test]
fn a_document_can_nest_only_so_deep() {
    let nested = |depth| format!("{}<p>deep</p>{}", "<div>".repeat(depth), "</div>".repeat(depth));
    for depth in [400, 100_000] {
        let error = error(&Epub::one(&nested(depth)).build(), ImportLimits::default());
        assert!(matches!(error, ImportError::UnparsableXml { path, .. } if path == "OEBPS/a.xhtml"));
    }
    // As deep as allowed, on a thread as small as those of a phone.
    let quotations = format!("{}<p>deep</p>{}", "<blockquote>".repeat(250), "</blockquote>".repeat(250));
    let work = move || assert_eq!(texts(&Epub::one(&quotations).build().import().unwrap().book), ["deep"]);
    std::thread::Builder::new().stack_size(512 << 10).spawn(work).unwrap().join().unwrap();
}

#[test]
fn a_file_that_is_no_archive_is_refused() {
    let mut book = long_book();
    book.path = book.folder("other").join("text.epub");
    std::fs::write(&book.path, "plain text").unwrap();
    assert!(matches!(error(&book, ImportLimits::default()), ImportError::UnreadableArchive(_)));
}

const AES: &str = "http://www.w3.org/2001/04/xmlenc#aes128-cbc";

#[test]
fn obfuscated_fonts_are_no_protection() {
    let mut epub = Epub::one("<p>Readable.</p>");
    epub.files.push(("OEBPS/font.otf".into(), vec![1, 2, 3]));
    epub.encrypt("OEBPS/font.otf", "http://www.idpf.org/2008/embedding");
    let ImportedBook { book, report, .. } = epub.import();
    assert_eq!(texts(&book), ["Readable."]);
    assert!(report.of(Severity::Note).any(|issue| issue.kind == IssueKind::Encryption));
}

#[test]
fn a_text_that_is_encrypted_is_protected() {
    let mut epub = Epub::new();
    epub.raw("a.xhtml", vec![0x8F, 0x13, 0x77, 0x02, 0xFF, 0x00, 0x41]);
    epub.encrypt("OEBPS/a.xhtml", AES);
    let error = error(&epub.build(), ImportLimits::default());
    assert!(matches!(error, ImportError::DrmProtected(paths) if paths == ["OEBPS/a.xhtml"]));
}

#[test]
fn a_text_that_is_listed_as_encrypted_and_can_be_read_is_imported() {
    let mut epub = Epub::one("<p>Readable.</p>");
    epub.encrypt("OEBPS/a.xhtml", AES);
    assert_eq!(texts(&epub.import().book), ["Readable."]);
}

#[test]
fn an_encrypted_image_is_a_missing_one() {
    let mut epub = Epub::one(r#"<p>Text.</p><img src="pic.png" alt="A"/>"#);
    epub.image("pic.png", &[1, 2]);
    epub.encrypt("OEBPS/pic.png", AES);
    let ImportedBook { book, report, .. } = epub.import();
    assert!(book.resources.is_empty());
    assert!(report.of(Severity::Loss).any(|issue| issue.kind == IssueKind::MissingResource));
}

#[test]
fn a_broken_document_without_encryption_is_not_called_protected() {
    let mut epub = Epub::new();
    epub.raw("a.xhtml", b"<html><body><p>oops</body></html>".into());
    assert!(matches!(error(&epub.build(), ImportLimits::default()), ImportError::UnparsableXml { .. }));
}

#[test]
fn an_encrypted_image_in_the_spine_is_a_missing_one() {
    let mut epub = Epub::one("<p>Text.</p>");
    epub.item("i.jpg", "image/jpeg", vec![1, 2]);
    epub.encrypt("OEBPS/i.jpg", AES);
    let ImportedBook { book, report, .. } = epub.import();
    assert!(book.resources.is_empty());
    assert!(report.of(Severity::Loss).any(|issue| issue.kind == IssueKind::MissingResource));
}

#[test]
fn bytes_of_a_damaged_file_count_too() {
    // Stored, so that a changed byte breaks only the checksum.
    let folder = tempfile::tempdir().unwrap();
    let path = folder.path().join("damaged.epub");
    let mut writer = zip::ZipWriter::new(std::fs::File::create(&path).unwrap());
    let stored = zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
    writer.start_file("i.png", stored).unwrap();
    std::io::Write::write_all(&mut writer, &[b'x'; 1000]).unwrap();
    writer.finish().unwrap();
    let mut bytes = std::fs::read(&path).unwrap();
    let at = bytes.windows(4).position(|window| window == b"xxxx").unwrap();
    bytes[at] = b'y';
    std::fs::write(&path, bytes).unwrap();

    let limits = ImportLimits { total_bytes: 1500, ..ImportLimits::default() };
    let mut archive = EpubArchive::open(&path, limits).unwrap();
    assert!(matches!(archive.sha256("i.png"), Err(ImportError::UnreadableArchive(_))));
    assert!(matches!(archive.sha256("i.png"), Err(ImportError::ArchiveTooLarge(_))));
}
