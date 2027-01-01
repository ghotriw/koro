//! The tests of koro-swift's `KoroLibrary` for what is here so far, and those of what is new: the store, its files and
//! what a killed app leaves.

mod audio;
mod chosen;
mod convergence;
mod crash;
mod edits;
mod folders;
mod import;
mod jobs;
mod merge;
mod notices;
mod opening;
mod positions;
mod reading;
mod recent;
mod screens;

use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use koro_book::{TextIdentity, sha256_hex};
use tempfile::TempDir;

use crate::change::Change;
use crate::commands::{entry, folder};
use crate::records::*;
use crate::store::{self, Record};
use crate::*;

/// A library in a folder that goes away with it.
struct Fixture {
    library: Library,
    root: TempDir,
}

impl std::ops::Deref for Fixture {
    type Target = Library;
    fn deref(&self) -> &Library {
        &self.library
    }
}

fn library() -> Fixture {
    let root = tempfile::tempdir().unwrap();
    Fixture { library: Library::open(root.path()).unwrap(), root }
}

fn properties(name: &str) -> FolderProperties {
    FolderProperties { name: name.into(), icon: "star".into(), continuous_playback: true }
}

impl Library {
    /// The clock stands still at this time from now on.
    fn set_time(&self, now: i64) {
        *self.clock.set.lock().unwrap() = Some(Time(now));
    }

    fn new_folder(&self, name: &str, parent: Option<Uuid>) -> Uuid {
        self.add_folder(properties(name), None, parent).unwrap()
    }

    fn new_entry(&self, folder: Uuid, body: &str) -> Uuid {
        self.add_entry(folder, "Entry".into(), body, None).unwrap()
    }

    fn folder_record(&self, id: Uuid) -> FolderRecord {
        self.read(|store| folder(store, id)).unwrap()
    }

    fn entry_record(&self, id: Uuid) -> EntryRecord {
        self.read(|store| entry(store, id)).unwrap()
    }

    fn change_record<R: Record>(&self, id: Uuid, work: impl FnOnce(&mut R)) {
        self.change(|change| {
            let mut record = R::find(change, id)?.unwrap();
            work(&mut record);
            record.save(change)
        })
        .unwrap();
    }

    fn tombstone(&self, id: Uuid) -> Option<Tombstone> {
        self.read(|store| Tombstone::find(store, id)).unwrap()
    }

    /// Listens to the audio the entry has.
    fn listen(&self, id: Uuid, seconds: f64, duration: Option<f64>) -> Result<()> {
        let audio = self.entry(id).unwrap().audio_hash.unwrap();
        self.save_listened(id, &audio, seconds, duration)
    }

    /// Whatever audio they have, as the user sees it.
    fn remove_all_audio(&self, entries: &[Uuid]) -> u32 {
        self.remove_audio(&self.agreed(entries), None).unwrap()
    }

    /// What the user is asked about now.
    fn agreed(&self, entries: &[Uuid]) -> Vec<AgreedAudio> {
        let agreed = |&id: &Uuid| {
            let entry = self.entry(id).ok()?;
            Some(AgreedAudio {
                entry: id,
                hash: entry.audio_hash?,
                is_recording: matches!(entry.audio_origin, Some(AudioOrigin::UserFile { .. })),
            })
        };
        entries.iter().filter_map(agreed).collect()
    }

    fn save_listened(&self, id: Uuid, audio: &str, seconds: f64, duration: Option<f64>) -> Result<()> {
        let audio = audio.to_owned();
        self.note(&[Progress::Listened { entry: id, audio, seconds, duration, place: None, moves_book: true }])?;
        self.store()
    }

    /// An edit of what the entry says now.
    fn edit_now(&self, id: Uuid, title: Option<&str>, body: Option<&str>, deleting_recording: bool) -> Result<()> {
        let now = self.entry(id)?;
        let title = title.map(|to| TextChange { from: now.title, to: to.into() });
        let body = body.map(|to| TextChange { from: self.markdown(id).unwrap_or_default(), to: to.into() });
        self.edit_entry(id, title, body, if deleting_recording { now.audio_hash.as_deref() } else { None })
    }

    /// Sets all properties.
    fn set_properties(&self, id: Uuid, new: FolderProperties) {
        let now = self.folder(id).unwrap();
        let from = FolderProperties { name: now.name, icon: now.icon, continuous_playback: now.continuous_playback };
        self.change_folder(id, from, new, None).unwrap();
    }

    /// Another cover and nothing else.
    fn set_cover(&self, id: Uuid, image: Option<&[u8]>) -> Result<()> {
        let cover = image.map_or(CoverChange::Remove, |image| CoverChange::Set(image.into()));
        self.change_folder(id, properties(""), properties(""), Some(cover))
    }

    /// The notes of one entry.
    fn notes_of(&self, entry: Uuid) -> Vec<Note> {
        self.notes(NotesScope::Entry(entry)).unwrap().into_iter().flat_map(|section| section.notes).collect()
    }

    /// Where a place in an earlier text of the entry is now.
    fn current_offset(&self, id: Uuid, offset: u32, made_in: &TextIdentity) -> Option<u32> {
        self.reopen_entry(id, offset, made_in).unwrap().place.map(|place| place.offset)
    }

    /// Where the book opens at an anchor of a chapter.
    fn anchor_offset(&self, book: Uuid, entry: Uuid, anchor: &str) -> u32 {
        let place = OpeningPlace::Chapter { entry, anchor: Some(anchor.into()) };
        let place = self.open_book(book, place).unwrap().place.unwrap();
        assert_eq!(place.entry, entry);
        place.offset
    }

    fn count(&self, table: &str) -> i64 {
        let sql = format!("SELECT count(*) FROM {table}");
        self.read(|store| Ok(store.query_row(&sql, [], |row| row.get(0))?)).unwrap()
    }

    /// The names of the folders shown in `parent`.
    fn names(&self, parent: Option<Uuid>) -> Vec<String> {
        self.folders().unwrap().into_iter().filter(|folder| folder.parent == parent).map(|folder| folder.name).collect()
    }

    /// Every change fails when it is stored, until `false`.
    fn refuse_to_store(&self, refuses: bool) {
        let mut store = self.writer.lock().unwrap();
        store.commit_hook(refuses.then_some(|| true)).unwrap();
    }

    /// Every file of the library, by its path in it.
    fn file_names(&self) -> Vec<String> {
        [&self.files.audio, &self.files.covers, &self.files.books, &self.files.chosen, &self.files.making]
            .into_iter()
            .flat_map(|folder| files_in(folder))
            .collect()
    }
}

fn files_in(folder: &Path) -> Vec<String> {
    let mut found = vec![];
    for item in std::fs::read_dir(folder).unwrap() {
        let path = item.unwrap().path();
        if path.is_dir() {
            found.extend(files_in(&path));
        } else {
            found.push(path.file_name().unwrap().to_str().unwrap().to_owned());
        }
    }
    found.sort();
    found
}

#[derive(Default)]
struct Recorder(Mutex<Vec<Changes>>);

impl Observer for Recorder {
    fn changed(&self, changes: Changes) {
        self.0.lock().unwrap().push(changes);
    }
}

fn recorder(library: &Library) -> Arc<Recorder> {
    let recorder = Arc::new(Recorder::default());
    library.set_observer(Some(recorder.clone()));
    recorder
}

/// A book of two chapters with an image, and notes in the same chapter and in the other one.
fn epub(folder: &Path) -> PathBuf {
    epub_with(folder, "")
}

/// `more` comes at the end of the first chapter.
fn epub_with(folder: &Path, more: &str) -> PathBuf {
    let nav = r##"<li><a href="one.xhtml">One</a></li><li><a href="two.xhtml">Two</a><ol><li><a href="two.xhtml#n7">Seven</a></li></ol></li>"##;
    epub_of(folder, more, nav)
}

/// `nav` are the items of the contents.
fn epub_of(folder: &Path, more: &str, nav: &str) -> PathBuf {
    let chapter = |body: &str| {
        format!(
            r#"<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>t</title></head><body>{body}</body></html>"#
        )
    };
    let one = chapter(&format!(
        r##"<h1>One</h1><p>Local<a epub:type="noteref" href="#n1">1</a> and far<a epub:type="noteref" href="two.xhtml#n7">7</a>. <a href="two.xhtml">Next</a></p><img src="pic.png" alt="Map"/><aside epub:type="footnote" id="n1"><p>The local note.</p></aside>{more}"##
    ));
    let two = chapter(r#"<h1>Two</h1><p>Second chapter text.</p><p id="n7">Seven is here.</p>"#);
    let three = chapter("<p>Third.</p>");
    let package = r#"<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">1</dc:identifier><dc:title>Test Book</dc:title><dc:language>en</dc:language><dc:creator>Ann Author</dc:creator><dc:description>&lt;p&gt;About it.&lt;/p&gt;</dc:description></metadata><manifest><item id="one" href="one.xhtml" media-type="application/xhtml+xml"/><item id="two" href="two.xhtml" media-type="application/xhtml+xml"/><item id="three" href="three.xhtml" media-type="application/xhtml+xml"/><item id="pic" href="pic.png" media-type="image/png" properties="cover-image"/><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/></manifest><spine><itemref idref="one"/><itemref idref="two"/><itemref idref="three" linear="no"/></spine></package>"#;
    let nav = chapter(&format!(r#"<nav epub:type="toc"><ol>{nav}</ol></nav>"#));
    let container = r#"<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="O/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>"#;
    let path = folder.join("book.epub");
    let mut archive = zip::ZipWriter::new(std::fs::File::create(&path).unwrap());
    for (name, data) in [
        ("META-INF/container.xml", container.as_bytes()),
        ("O/content.opf", package.as_bytes()),
        ("O/one.xhtml", one.as_bytes()),
        ("O/two.xhtml", two.as_bytes()),
        ("O/three.xhtml", three.as_bytes()),
        ("O/nav.xhtml", nav.as_bytes()),
        ("O/pic.png", &[1, 2, 3, 4, 5]),
    ] {
        archive.start_file(name, zip::write::SimpleFileOptions::default()).unwrap();
        archive.write_all(data).unwrap();
    }
    archive.finish().unwrap();
    path
}

/// Goes on to the end, and makes the cover from the bytes of the image.
struct Importing;

impl ImportObserver for Importing {
    fn progress(&self, _: ImportStep, _: f64) -> bool {
        true
    }
    fn cover(&self, image: &Path) -> Option<Vec<u8>> {
        std::fs::read(image).ok()
    }
}

fn request(file: PathBuf, parent: Option<Uuid>) -> ImportRequest {
    let speech = Some(Speech { voice: "aoede".into(), speed: 1.0 });
    ImportRequest { file, file_name: None, parent, speech }
}

impl Fixture {
    fn import(&self, parent: Option<Uuid>) -> Result<ImportOutcome> {
        self.import_book(request(epub(self.root.path()), parent), &Importing)
    }

    /// A file outside the library.
    fn staged(&self, contents: &str) -> PathBuf {
        let path = self.root.path().join(format!("{}.m4a", Uuid::new_v4()));
        std::fs::write(&path, contents).unwrap();
        path
    }
}

fn word(start_offset: u32, end_offset: u32, start: f64, end: f64) -> TimedWord {
    TimedWord { start_offset, end_offset, start, end }
}

/// "one two three", a word every `pace` seconds.
fn timings(pace: f64) -> Vec<TimedWord> {
    vec![word(0, 3, 0.0, pace), word(4, 7, pace, 2.0 * pace), word(8, 13, 2.0 * pace, 3.0 * pace)]
}

fn sha(text: &str) -> String {
    sha256_hex(text.as_bytes())
}

fn generated() -> AudioOrigin {
    AudioOrigin::Generated { voice: "aoede".into(), speed: 1.0, model_version: "1".into() }
}

fn recording() -> AudioOrigin {
    AudioOrigin::UserFile { name: "a.mp3".into() }
}
