//! Those of `SyncFolderTests`, `FolderSyncTests` and `FolderMergeTests` of koro-swift that are about the folder. What the
//! merge does is tested in `koro-library`.

mod cleaning;
mod histories;
mod killed;
mod layout;
mod publishing;
mod schedule;
mod taking;

use std::collections::{BTreeMap, HashSet};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use koro_book::sha256_hex;
use koro_library::*;
use tempfile::TempDir;

use crate::Error;
use crate::folder::Result as FolderResult;
use crate::*;

type Tell = Box<dyn FnMut(&str) + Send>;

/// A shared folder that can be as bad as real ones.
pub struct Shared {
    root: TempDir,
    disk: DiskFolder,
    /// Parts of names that are not on the device yet, with how often they are still asked for in vain.
    coming: Mutex<BTreeMap<String, usize>>,
    /// Parts of names that cannot be put.
    refused: Mutex<HashSet<String>>,
    /// Nothing can be deleted.
    keeps: AtomicBool,
    /// Told the name of each file before it is put.
    before_put: Mutex<Option<Tell>>,
    before_copy: Mutex<Option<Tell>>,
    after_delete: Mutex<Option<Tell>>,
    pub asked: Mutex<Vec<String>>,
    pub put: Mutex<Vec<String>>,
}

const FOR_EVER: usize = usize::MAX;

impl Shared {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let disk = DiskFolder::new(root.path());
        Self {
            root,
            disk,
            coming: Mutex::default(),
            refused: Mutex::default(),
            keeps: AtomicBool::default(),
            before_put: Mutex::default(),
            before_copy: Mutex::default(),
            after_delete: Mutex::default(),
            asked: Mutex::default(),
            put: Mutex::default(),
        }
    }

    fn delay(&self, part: &str, times: usize) {
        self.coming.lock().unwrap().insert(part.into(), times);
    }

    fn bring_all(&self) {
        self.coming.lock().unwrap().clear();
    }

    fn names(&self, prefix: &str) -> Vec<String> {
        self.disk.list(prefix).unwrap().into_iter().map(|file| file.name).filter(|name| !name.ends_with('/')).collect()
    }

    fn manifests(&self, device: &Device) -> Vec<String> {
        self.names(&format!("devices/{}/", device.sync_device().unwrap()))
    }

    fn object(&self, hash: &str) -> PathBuf {
        self.root.path().join(crate::layout::object(hash).unwrap())
    }
}

impl SharedFolder for Shared {
    fn list(&self, prefix: &str) -> FolderResult<Vec<SharedFile>> {
        self.disk.list(prefix)
    }

    fn copy(&self, name: &str, destination: &Path) -> FolderResult<Copied> {
        self.asked.lock().unwrap().push(name.into());
        if let Some(tell) = self.before_copy.lock().unwrap().as_mut() {
            tell(name);
        }
        if let Some((_, times)) = self.coming.lock().unwrap().iter_mut().find(|(part, _)| name.contains(*part))
            && *times > 0
        {
            *times -= 1;
            return Ok(Copied::Coming);
        }
        self.disk.copy(name, destination)
    }

    fn put(&self, file: &Path, name: &str) -> FolderResult<()> {
        if let Some(tell) = self.before_put.lock().unwrap().as_mut() {
            tell(name);
        }
        if self.refused.lock().unwrap().iter().any(|part| name.contains(part)) {
            return Err(FolderError::Full);
        }
        self.put.lock().unwrap().push(name.into());
        self.disk.put(file, name)
    }

    fn delete(&self, name: &str) -> FolderResult<()> {
        if self.keeps.load(Ordering::Relaxed) {
            return Err(FolderError::Failed { reason: "kept".into() });
        }
        self.disk.delete(name)?;
        if let Some(tell) = self.after_delete.lock().unwrap().as_mut() {
            tell(name);
        }
        Ok(())
    }

    fn wait(&self, _: Duration) {}
}

pub struct Device {
    library: Option<Library>,
    root: TempDir,
    syncs_audio: bool,
}

impl std::ops::Deref for Device {
    type Target = Library;
    fn deref(&self) -> &Library {
        self.library.as_ref().unwrap()
    }
}

impl Device {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let library = Library::open(&root.path().join("library"));
        Self { library: Some(library.unwrap()), root, syncs_audio: true }
    }

    fn options(&self, folder: &dyn SharedFolder) -> Options {
        let FolderState::Library(library) = look(folder).unwrap() else { panic!("no library") };
        let name = self.root.path().file_name().unwrap().to_string_lossy().into_owned();
        let patience = Duration::from_millis(20);
        Options { library, device_name: name, syncs_audio: self.syncs_audio, patience, wish: None }
    }

    fn try_sync(&self, folder: &dyn SharedFolder) -> crate::Result<Outcome> {
        sync(self, folder, &self.options(folder), &Silent)
    }

    fn sync(&self, folder: &dyn SharedFolder) -> Outcome {
        self.try_sync(folder).unwrap()
    }

    fn sync_and(&self, folder: &dyn SharedFolder, wish: Wish) -> Outcome {
        sync(self, folder, &Options { wish: Some(wish), ..self.options(folder) }, &Silent).unwrap()
    }

    /// Replaces the library by the one in `state`, or by an empty one.
    fn go_back(&mut self, state: Option<&Path>) {
        self.library = None;
        let own = self.root.path().join("library");
        std::fs::remove_dir_all(&own).unwrap();
        if let Some(state) = state {
            copy_folder(state, &own);
        }
        self.library = Some(Library::open(&own).unwrap());
    }

    /// A copy of the whole library as it is now.
    fn state(&mut self) -> TempDir {
        self.library = None;
        let copy = tempfile::tempdir().unwrap();
        let own = self.root.path().join("library");
        copy_folder(&own, copy.path());
        self.library = Some(Library::open(&own).unwrap());
        copy
    }

    fn add_named_folder(&self, name: &str) -> Uuid {
        self.add_folder(
            FolderProperties { name: name.into(), icon: "star".into(), continuous_playback: true },
            None,
            None,
        )
        .unwrap()
    }

    fn add_text(&self, folder: Uuid, body: &str) -> Uuid {
        self.add_entry(folder, "Entry".into(), body, None).unwrap()
    }

    fn rewrite(&self, entry: Uuid, body: &str) {
        let change = TextChange { from: self.markdown(entry).unwrap(), to: body.into() };
        self.edit_entry(entry, None, Some(change), None).unwrap();
    }

    fn rename(&self, entry: Uuid, title: &str) {
        let change = TextChange { from: self.entry(entry).unwrap().title, to: title.into() };
        self.edit_entry(entry, Some(change), None, None).unwrap();
    }

    /// Audio with these bytes, which says the first word. Returns its hash.
    fn add_audio(&self, entry: Uuid, sound: &str, is_recording: bool) -> String {
        let file = self.root.path().join("sound.m4a");
        std::fs::write(&file, sound).unwrap();
        let entry = self.entry(entry).unwrap();
        let origin = if is_recording {
            AudioOrigin::UserFile { name: "mine.m4a".into() }
        } else {
            AudioOrigin::Generated { voice: "phonon:Anna".into(), speed: 1.0, model_version: "1".into() }
        };
        let words = vec![TimedWord { start_offset: 0, end_offset: 3, start: 0.0, end: 1.0 }];
        self.install_audio(entry.id, NewAudio { file, origin, text: entry.text, words }).unwrap();
        sha256_hex(sound.as_bytes())
    }

    fn sound(&self, entry: Uuid) -> Option<String> {
        match self.entry(entry).unwrap().audio {
            AudioState::Here(file) => Some(std::fs::read_to_string(file).unwrap()),
            _ => None,
        }
    }

    fn import(&self) -> Uuid {
        let file = epub(self.root.path());
        let request = ImportRequest { file, file_name: None, parent: None, speech: None };
        self.import_book(request, &Importing).unwrap();
        self.folders().unwrap().into_iter().find(|folder| folder.name == "Test Book").unwrap().id
    }

    fn titles(&self) -> Vec<String> {
        let folders = self.folders().unwrap();
        let mut titles: Vec<_> =
            folders.iter().flat_map(|folder| self.entries(folder.id).unwrap()).map(|entry| entry.title).collect();
        titles.sort();
        titles
    }

    /// Everything in the library can be read, and is what its hash says.
    fn check(&self) {
        let manifest = self.manifest().unwrap();
        let file = self.root.path().join("checked");
        for object in manifest.objects() {
            let is_here = self.copy_object(&object, &file).unwrap();
            assert!(is_here || !object.is_required(), "{object:?}");
        }
    }
}

struct Importing;

impl ImportObserver for Importing {
    fn progress(&self, _: ImportStep, _: f64) -> bool {
        true
    }
    fn cover(&self, image: &Path) -> Option<Vec<u8>> {
        // Made small, so it is another file than the image.
        std::fs::read(image).ok().map(|image| image[1..].to_vec())
    }
}

fn copy_folder(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for item in std::fs::read_dir(from).unwrap() {
        let item = item.unwrap();
        let to = to.join(item.file_name());
        if item.path().is_dir() {
            copy_folder(&item.path(), &to);
        } else {
            std::fs::copy(item.path(), to).unwrap();
        }
    }
}

/// A Mac whose library is in the folder, and a phone that has not synced yet.
fn pair() -> (Shared, Device, Device) {
    let (folder, mac, phone) = (Shared::new(), Device::new(), Device::new());
    create_library(&mac, &folder).unwrap();
    (folder, mac, phone)
}

/// Syncs until nobody has anything new to say, and returns what the last syncs said.
fn settle(folder: &Shared, devices: &[&Device]) -> Vec<Outcome> {
    for _ in 0..10 {
        let outcomes: Vec<_> = devices.iter().map(|device| device.sync(folder)).collect();
        if outcomes.iter().all(|outcome| !outcome.has_published) {
            return outcomes;
        }
    }
    panic!("they answer each other for ever");
}

fn assert_same(devices: &[&Device]) {
    for pair in devices.windows(2) {
        assert_eq!(pair[0].manifest().unwrap(), pair[1].manifest().unwrap());
    }
}

fn epub(folder: &Path) -> PathBuf {
    let page = |body: &str| {
        format!(r#"<html xmlns="http://www.w3.org/1999/xhtml"><head><title>t</title></head><body>{body}</body></html>"#)
    };
    let one = page(r#"<h1>One</h1><p>The first chapter.</p><img src="pic.png" alt="Map"/>"#);
    let two = page("<h1>Two</h1><p>The second chapter.</p>");
    let package = r#"<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">1</dc:identifier><dc:title>Test Book</dc:title><dc:language>en</dc:language></metadata><manifest><item id="one" href="one.xhtml" media-type="application/xhtml+xml"/><item id="two" href="two.xhtml" media-type="application/xhtml+xml"/><item id="pic" href="pic.png" media-type="image/png" properties="cover-image"/></manifest><spine><itemref idref="one"/><itemref idref="two"/></spine></package>"#;
    let container = r#"<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>"#;
    let path = folder.join("book.epub");
    let mut archive = zip::ZipWriter::new(std::fs::File::create(&path).unwrap());
    for (name, data) in [
        ("META-INF/container.xml", container.as_bytes()),
        ("content.opf", package.as_bytes()),
        ("one.xhtml", one.as_bytes()),
        ("two.xhtml", two.as_bytes()),
        ("pic.png", &[1, 2, 3, 4, 5]),
    ] {
        archive.start_file(name, zip::write::SimpleFileOptions::default()).unwrap();
        archive.write_all(data).unwrap();
    }
    archive.finish().unwrap();
    path
}
