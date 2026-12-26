//! Small EPUB files made for a test, so that the repository has no binary ones.

use std::fs::File;
use std::io::Write;
use std::ops::ControlFlow;
use std::path::PathBuf;

use tempfile::TempDir;
use zip::write::SimpleFileOptions;

use super::source_text;
use crate::*;

#[derive(Clone)]
pub struct Item {
    pub href: String,
    pub media_type: String,
    pub linear: bool,
    pub in_spine: bool,
    pub data: Vec<u8>,
}

pub struct Epub {
    pub title: Option<&'static str>,
    pub metadata: String,
    pub items: Vec<Item>,
    /// More entries, written as given, even when their names are unsafe.
    pub files: Vec<(String, Vec<u8>)>,
    pub nav: Option<String>,
    pub ncx: Option<String>,
    pub encryption: Option<String>,
    /// The item whose file is left out of the archive.
    pub omitted: Option<&'static str>,
}

/// A label, a link and what is nested below.
pub struct Nav(pub &'static str, pub Option<&'static str>, pub Vec<Nav>);

pub fn nav(label: &'static str, href: &'static str) -> Nav {
    Nav(label, Some(href), vec![])
}

pub fn xhtml(body: &str, lang: Option<&str>) -> String {
    let lang = lang.map(|lang| format!(r#" xml:lang="{lang}" lang="{lang}""#)).unwrap_or_default();
    format!(
        r#"<?xml version="1.0" encoding="utf-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"{lang}>
<head><title>t</title></head>
<body>{body}</body>
</html>"#
    )
}

/// A file in a folder that goes away with it.
pub struct Built {
    folder: TempDir,
    pub path: PathBuf,
}

impl Built {
    pub fn import(&self) -> Result<ImportedBook, ImportError> {
        self.import_with(ImportLimits::default())
    }

    pub fn import_with(&self, limits: ImportLimits) -> Result<ImportedBook, ImportError> {
        import_epub(&self.path, ImportOptions { limits, file_name: None }, &mut |_| ControlFlow::Continue(()))
    }

    pub fn folder(&self, name: &str) -> PathBuf {
        let path = self.folder.path().join(name);
        std::fs::create_dir(&path).unwrap();
        path
    }
}

impl Epub {
    pub fn new() -> Self {
        Self {
            title: Some("Test Book"),
            metadata: String::new(),
            items: vec![],
            files: vec![],
            nav: None,
            ncx: None,
            encryption: None,
            omitted: None,
        }
    }

    pub fn of(chapters: &[(&str, &str)]) -> Self {
        let mut epub = Self::new();
        for (name, body) in chapters {
            epub.chapter(name, body);
        }
        epub
    }

    pub fn one(body: &str) -> Self {
        Self::of(&[("a.xhtml", body)])
    }

    pub fn chapter(&mut self, name: &str, body: &str) -> &mut Item {
        self.raw(name, xhtml(body, None).into_bytes())
    }

    pub fn raw(&mut self, name: &str, data: Vec<u8>) -> &mut Item {
        self.item(name, "application/xhtml+xml", data)
    }

    pub fn item(&mut self, name: &str, media_type: &str, data: Vec<u8>) -> &mut Item {
        self.items.push(Item { href: name.into(), media_type: media_type.into(), linear: true, in_spine: true, data });
        self.items.last_mut().unwrap()
    }

    pub fn image(&mut self, name: &str, data: &[u8]) {
        self.item(name, "image/png", data.into()).in_spine = false;
    }

    pub fn contents(&mut self, entries: Vec<Nav>) {
        fn list(entries: &[Nav]) -> String {
            let item = |Nav(label, href, children): &Nav| {
                let head = match href {
                    Some(href) => format!(r#"<a href="{href}">{label}</a>"#),
                    None => format!("<span>{label}</span>"),
                };
                let nested = if children.is_empty() { String::new() } else { list(children) };
                format!("<li>{head}{nested}</li>")
            };
            format!("<ol>{}</ol>", entries.iter().map(item).collect::<String>())
        }
        self.nav = Some(xhtml(&format!(r#"<nav epub:type="toc">{}</nav>"#, list(&entries)), None));
    }

    /// Says that `path` is encrypted.
    pub fn encrypt(&mut self, path: &str, algorithm: &str) {
        self.encryption = Some(format!(
            r#"<?xml version="1.0"?>
<encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container" xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
<enc:EncryptedData><enc:EncryptionMethod Algorithm="{algorithm}"/>
<enc:CipherData><enc:CipherReference URI="{path}"/></enc:CipherData></enc:EncryptedData>
</encryption>"#
        ));
    }

    pub fn build(&self) -> Built {
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join("book.epub");
        let mut archive = zip::ZipWriter::new(File::create(&path).unwrap());
        let mut add = |path: &str, data: &[u8]| {
            archive.start_file(path, SimpleFileOptions::default()).unwrap();
            archive.write_all(data).unwrap();
        };
        add("mimetype", b"application/epub+zip");
        add(
            "META-INF/container.xml",
            br#"<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
<rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>"#,
        );
        let id = |href: &str| href.replace('.', "-");
        let mut manifest = String::new();
        let mut spine = String::new();
        for item in &self.items {
            let id = id(&item.href);
            manifest += &format!(r#"<item id="{id}" href="{}" media-type="{}"/>"#, item.href, item.media_type);
            if item.in_spine {
                spine += &format!(r#"<itemref idref="{id}"{}/>"#, if item.linear { "" } else { r#" linear="no""# });
            }
        }
        if self.nav.is_some() {
            manifest += r#"<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>"#;
        }
        if self.ncx.is_some() {
            manifest += r#"<item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>"#;
        }
        let title = self.title.map(|title| format!("<dc:title>{title}</dc:title>")).unwrap_or_default();
        let package = format!(
            r#"<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
<metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
<dc:identifier id="id">urn:uuid:1</dc:identifier>{title}<dc:language>en</dc:language>
<dc:creator>Ann Author</dc:creator>{}
</metadata>
<manifest>{manifest}</manifest>
<spine{}>{spine}</spine>
</package>"#,
            self.metadata,
            if self.ncx.is_some() { r#" toc="ncx""# } else { "" }
        );
        add("OEBPS/content.opf", package.as_bytes());
        let mut written = vec![];
        for item in &self.items {
            // One document can be in the spine twice.
            if self.omitted != Some(&item.href) && !written.contains(&&item.href) {
                add(&format!("OEBPS/{}", item.href), &item.data);
                written.push(&item.href);
            }
        }
        for (path, text) in [
            ("OEBPS/nav.xhtml", &self.nav),
            ("OEBPS/toc.ncx", &self.ncx),
            ("META-INF/encryption.xml", &self.encryption),
        ] {
            if let Some(text) = text {
                add(path, text.as_bytes());
            }
        }
        for (path, data) in &self.files {
            add(path, data);
        }
        archive.finish().unwrap();
        Built { folder, path }
    }

    /// Imports the book, and checks that it is whole and that its text is that of the source.
    pub fn import(&self) -> ImportedBook {
        let imported = self.build().import().unwrap();
        assert_eq!(imported.book.issues(), []);
        let sources = self.items.iter().filter(|item| item.media_type == "application/xhtml+xml");
        let sources: Vec<_> = sources.map(|item| (format!("OEBPS/{}", item.href), item.data.as_slice())).collect();
        source_text::assert_nothing_lost(&imported.book, &sources);
        imported
    }
}

pub fn texts(book: &BookDocument) -> Vec<String> {
    book.chapters.iter().map(|chapter| chapter.document.projection().text().to_owned()).collect()
}

pub fn titles(book: &BookDocument) -> Vec<Option<&str>> {
    book.chapters.iter().map(|chapter| chapter.title.as_deref()).collect()
}

pub fn ids(book: &BookDocument) -> Vec<&str> {
    book.chapters.iter().map(|chapter| chapter.id.as_str()).collect()
}

/// Where the source fragment of this name went.
pub fn reference<'a>(book: &'a BookDocument, fragment: &str) -> &'a SourceReference {
    book.source_references.iter().find(|reference| reference.fragment.as_deref() == Some(fragment)).unwrap()
}

pub fn anchor_of(book: &BookDocument, fragment: &str) -> String {
    reference(book, fragment).anchor.clone().unwrap()
}

/// The inlines of a paragraph.
pub fn inlines(block: &Block) -> &[Inline] {
    match &block.content {
        Content::Paragraph { inlines } => inlines,
        other => panic!("no paragraph: {other:?}"),
    }
}
