use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::sync::Arc;

use koro_book::sha256_hex;
use koro_speech::Error;
use tempfile::TempDir;

use crate::{ModelError, ModelState, Models, Pack, PackFile, SpeechEngine};

const CONTENT: [(&str, &str); 2] = [("a.bin", "aaaa"), ("sub/b.bin", "bbbbbb")];

struct Test {
    root: TempDir,
    models: Models,
}

fn pack(id: &str, revision: char, content: &[(&str, &str)]) -> Pack {
    let file = |(path, content): &(&str, &str)| PackFile {
        path: path.to_string(),
        size: content.len() as u64,
        sha256: sha256_hex(content.as_bytes()),
    };
    Pack {
        id: id.into(),
        version: format!("version {revision}"),
        repository: "koro/model".into(),
        revision: revision.to_string().repeat(40),
        unpacked: 100,
        files: content.iter().map(file).collect(),
    }
}

fn test() -> Test {
    let root = tempfile::tempdir().unwrap();
    let models = open(&root, vec![pack("phonon", 'a', &CONTENT)]);
    Test { root, models }
}

fn open(root: &TempDir, packs: Vec<Pack>) -> Models {
    let engine = SpeechEngine::new(koro_speech::UNITS, |name, _| Err(Error::Voice(name.into())));
    Models::open(root.path().join("Models"), packs, Arc::new(engine))
}

impl Test {
    /// The app of another version is started.
    fn starts_again(&mut self, packs: Vec<Pack>) {
        self.models = open(&self.root, packs);
    }

    fn load(&self) -> Vec<String> {
        self.models.load("phonon", u64::MAX).unwrap().into_iter().map(|file| file.path).collect()
    }

    /// The system has loaded a file, with this content.
    fn arrives(&self, path: &str, content: &str) -> Result<(), ModelError> {
        let file = self.root.path().join("loaded by the system");
        fs::write(&file, content).unwrap();
        let pack = &self.models.packs()[0];
        let url = pack.url(pack.files.iter().find(|file| file.path == path).unwrap());
        let result = self.models.arrived("phonon", &url, &file);
        assert!(!file.exists(), "nothing is left with the system");
        result
    }

    fn install(&self) {
        self.load();
        CONTENT.iter().for_each(|(path, content)| self.arrives(path, content).unwrap());
    }

    fn state(&self) -> ModelState {
        self.models.state("phonon").unwrap()
    }

    fn path(&self, path: &str) -> PathBuf {
        self.root.path().join("Models").join(path)
    }

    fn rests(&self) -> usize {
        fs::read_dir(self.path(".loading")).map_or(0, Iterator::count)
    }
}

fn missing(loaded: u64) -> ModelState {
    ModelState::Missing { loaded, size: 10 }
}

const INSTALLED: ModelState = ModelState::Installed { size: 110, is_old: false };

#[test]
fn a_model_is_there_with_its_last_file() {
    let test = test();
    assert_eq!(test.state(), missing(0));
    assert_eq!(test.load(), ["a.bin", "sub/b.bin"]);
    test.arrives("a.bin", "aaaa").unwrap();
    assert_eq!(test.state(), missing(4));
    assert!(test.models.engines().is_empty());
    assert_eq!(test.load(), ["sub/b.bin"], "only what is missing");
    test.arrives("sub/b.bin", "bbbbbb").unwrap();
    assert_eq!(test.state(), INSTALLED);
    assert_eq!(test.models.engines(), ["phonon"]);
    assert_eq!(test.models.version("phonon").unwrap(), "version a");
    assert_eq!(fs::read_to_string(test.path("phonon/sub/b.bin")).unwrap(), "bbbbbb");
    assert_eq!(test.rests(), 0);
    assert!(test.load().is_empty());
}

#[test]
fn a_damaged_file_is_loaded_again() {
    let test = test();
    test.load();
    assert!(matches!(test.arrives("a.bin", "zzzz"), Err(ModelError::Damaged(path)) if path == "a.bin"));
    assert!(matches!(test.arrives("a.bin", "aaa"), Err(ModelError::Damaged(_))));
    assert_eq!(test.load(), ["a.bin", "sub/b.bin"]);
}

#[test]
fn a_file_that_comes_twice_does_no_harm() {
    let test = test();
    test.load();
    test.arrives("a.bin", "aaaa").unwrap();
    test.arrives("a.bin", "aaaa").unwrap();
    assert_eq!(test.state(), missing(4));
    test.arrives("sub/b.bin", "bbbbbb").unwrap();
    test.arrives("sub/b.bin", "bbbbbb").unwrap();
    assert_eq!((test.state(), test.rests()), (INSTALLED, 0));
}

#[test]
fn what_was_loaded_is_there_after_a_restart() {
    let mut test = test();
    test.load();
    test.arrives("a.bin", "aaaa").unwrap();
    test.starts_again(vec![pack("phonon", 'a', &CONTENT)]);
    assert_eq!(test.state(), missing(4));
    // The system went on without the app.
    test.arrives("sub/b.bin", "bbbbbb").unwrap();
    assert_eq!(test.state(), INSTALLED);
}

#[test]
fn a_file_of_a_deleted_model_brings_nothing_back() {
    let test = test();
    test.load();
    test.arrives("a.bin", "aaaa").unwrap();
    test.models.delete("phonon").unwrap();
    test.arrives("sub/b.bin", "bbbbbb").unwrap();
    assert_eq!((test.state(), test.rests()), (missing(0), 0));
}

#[test]
fn nothing_is_told_of_a_file_nobody_wants_any_more() {
    let test = test();
    test.load();
    test.models.delete("phonon").unwrap();
    test.arrives("a.bin", "zzzz").unwrap();
    let url = test.models.packs()[0].url(&test.models.packs()[0].files[0]);
    test.models.arrived("phonon", &url, &test.path("not there")).unwrap();
}

#[test]
fn a_model_stays_when_the_new_one_cannot_take_its_place() {
    let mut test = test();
    test.install();
    let new = pack("phonon", 'b', &[("c.bin", "cc")]);
    let loading = test.path(&format!(".loading/phonon-{}", new.revision));
    fs::create_dir_all(&loading).unwrap();
    fs::write(loading.join("c.bin"), "cc").unwrap();
    fs::write(loading.join(".installed"), "").unwrap();
    // The system moves no folder that cannot be written to.
    let set = |mode| fs::set_permissions(&loading, fs::Permissions::from_mode(mode)).unwrap();
    set(0o555);
    test.starts_again(vec![new.clone()]);
    assert_eq!(test.models.version("phonon").unwrap(), "version a");
    assert_eq!(fs::read_to_string(test.path("phonon/a.bin")).unwrap(), "aaaa");
    set(0o755);
    assert!(test.load().is_empty());
    assert_eq!(test.models.version("phonon").unwrap(), "version b");
    assert_eq!(test.rests(), 0);
}

#[test]
fn an_old_model_comes_back_when_the_new_one_fails_after_the_end_of_the_app() {
    let mut test = test();
    test.install();
    let new = pack("phonon", 'b', &[("c.bin", "cc")]);
    let loading = test.path(&format!(".loading/phonon-{}", new.revision));
    fs::create_dir_all(&loading).unwrap();
    fs::write(loading.join("c.bin"), "cc").unwrap();
    fs::rename(test.path("phonon"), test.path(".loading/old-phonon")).unwrap();
    // Its note cannot be written.
    fs::create_dir(loading.join(".installed")).unwrap();
    test.starts_again(vec![new]);
    assert_eq!(test.models.version("phonon").unwrap(), "version a");
    assert!(!test.path(".loading/old-phonon").exists());
}

#[test]
fn a_model_that_was_being_deleted_does_not_come_back() {
    let mut test = test();
    test.install();
    fs::create_dir_all(test.path(".loading")).unwrap();
    fs::rename(test.path("phonon"), test.path(".loading/gone-phonon")).unwrap();
    test.starts_again(vec![pack("phonon", 'a', &CONTENT)]);
    assert_eq!((test.state(), test.rests()), (missing(0), 0));
}

#[test]
fn a_model_is_deleted_whole() {
    let test = test();
    test.install();
    fs::create_dir_all(test.path("phonon/compiled by the system")).unwrap();
    test.models.delete("phonon").unwrap();
    assert_eq!((test.state(), test.rests()), (missing(0), 0));
    assert!(!test.path("phonon").exists());
    test.models.delete("phonon").unwrap();
}

#[test]
fn a_model_somebody_listens_to_is_not_deleted() {
    let test = test();
    test.install();
    test.models.engine().set_wanted(true);
    assert!(matches!(test.models.delete("phonon"), Err(ModelError::InUse)));
    assert_eq!(test.state(), INSTALLED);
    test.models.engine().set_wanted(false);
    test.models.delete("phonon").unwrap();
}

/// The engine can be at a chapter for minutes.
#[test]
fn a_model_that_was_not_there_waits_for_nobody() {
    let test = test();
    test.load();
    test.arrives("a.bin", "aaaa").unwrap();
    let (done, is_done) = std::sync::mpsc::channel();
    std::thread::scope(|scope| {
        let in_time = test.models.engine().wait_free_for(|| {
            scope.spawn(|| done.send(test.arrives("sub/b.bin", "bbbbbb")).unwrap());
            is_done.recv_timeout(std::time::Duration::from_secs(5)).is_ok()
        });
        assert!(in_time);
    });
    assert_eq!(test.state(), INSTALLED);
}

#[test]
fn an_old_model_stays_until_the_new_one_is_there() {
    let mut test = test();
    test.install();
    test.starts_again(vec![pack("phonon", 'b', &[("a.bin", "aaaa"), ("c.bin", "cc")])]);
    let old = ModelState::Installed { size: 110, is_old: true };
    assert_eq!(test.state(), old);
    assert_eq!(test.load(), ["a.bin", "c.bin"]);
    test.arrives("a.bin", "aaaa").unwrap();
    assert_eq!((test.state(), test.models.version("phonon").unwrap()), (old, "version a".into()));
    test.arrives("c.bin", "cc").unwrap();
    assert_eq!(test.state(), ModelState::Installed { size: 106, is_old: false });
    assert_eq!(test.models.version("phonon").unwrap(), "version b");
    assert!(!test.path("phonon/sub").exists());
}

#[test]
fn an_end_between_the_old_model_and_the_new_one_loses_no_file() {
    let mut test = test();
    test.install();
    // As if the old one was moved away and the new one not yet put in its place.
    fs::rename(test.path("phonon"), test.path(&format!(".loading/phonon-{}", "a".repeat(40)))).unwrap();
    test.starts_again(vec![pack("phonon", 'a', &CONTENT)]);
    assert_eq!(test.state(), INSTALLED);
    assert!(test.load().is_empty());
}

#[test]
fn a_launch_removes_what_no_model_needs() {
    let mut test = test();
    test.load();
    test.arrives("a.bin", "aaaa").unwrap();
    fs::create_dir_all(test.path(".loading/gone-phonon")).unwrap();
    test.starts_again(vec![pack("phonon", 'b', &CONTENT)]);
    assert_eq!((test.state(), test.rests()), (missing(0), 0));
}

#[test]
fn a_model_without_a_manifest_is_kept() {
    let mut test = test();
    test.install();
    test.starts_again(vec![]);
    assert_eq!(test.state(), INSTALLED);
    assert_eq!(test.models.engines(), ["phonon"]);
}

#[test]
fn a_model_that_was_put_there_by_hand_is_taken() {
    let test = test();
    fs::create_dir_all(test.path("phonon")).unwrap();
    fs::write(test.path("phonon/a.bin"), "aaaa").unwrap();
    assert_eq!(test.state(), ModelState::Installed { size: 4, is_old: false });
    assert_eq!(test.models.version("phonon").unwrap(), "version a");
}

#[test]
fn only_what_is_missing_needs_space() {
    let test = test();
    test.load();
    test.arrives("a.bin", "aaaa").unwrap();
    // Six bytes, a fifth more, and what the system unpacks.
    assert!(matches!(test.models.load("phonon", 106), Err(ModelError::NoSpace { needed: 107 })));
    assert_eq!(test.models.load("phonon", 107).unwrap().len(), 1);
}

#[test]
fn only_a_model_is_deleted() {
    let test = test();
    test.load();
    test.arrives("a.bin", "aaaa").unwrap();
    fs::create_dir_all(test.path("mine")).unwrap();
    fs::create_dir_all(test.root.path().join("Library")).unwrap();
    for name in ["mine", ".loading", "", ".", "..", "../Library", "phonon/.."] {
        assert!(matches!(test.models.delete(name), Err(ModelError::Unknown(_))), "{name}");
        assert!(matches!(test.models.state(name), Err(ModelError::Unknown(_))), "{name}");
        assert_eq!(test.models.version(name), None, "{name}");
    }
    assert!(test.path("mine").exists() && test.root.path().join("Library").exists());
    assert_eq!(test.state(), missing(4));
}

#[test]
fn an_engine_without_a_manifest_can_be_deleted() {
    let mut test = test();
    test.install();
    test.starts_again(vec![]);
    test.models.delete("phonon").unwrap();
    assert!(!test.path("phonon").exists());
}

#[test]
fn a_model_that_was_whole_at_the_end_of_the_app_is_there_at_the_next_launch() {
    let mut test = test();
    test.install();
    let content = [("a.bin", "aaaa"), ("c.bin", "cc")];
    let new = pack("phonon", 'b', &content);
    for (path, content) in content {
        let file = test.path(&format!(".loading/phonon-{}/{path}", new.revision));
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(file, content).unwrap();
    }
    test.starts_again(vec![new]);
    assert_eq!(test.models.version("phonon").unwrap(), "version b");
}

#[test]
fn a_model_nobody_knows_is_an_error() {
    let test = test();
    assert!(matches!(test.models.state("kokoro"), Err(ModelError::Unknown(_))));
    assert!(matches!(test.models.load("kokoro", u64::MAX), Err(ModelError::Unknown(_))));
}
