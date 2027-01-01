//! The process ends in the middle of a sync. The test runs itself again as the one that is killed.

use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering};

use super::*;

/// Ends the process before a call, so many calls after the first.
struct Killing {
    disk: DiskFolder,
    left: AtomicUsize,
}

impl Killing {
    fn count(&self) {
        if self.left.fetch_sub(1, Ordering::Relaxed) == 0 {
            std::process::abort();
        }
    }
}

impl SharedFolder for Killing {
    fn list(&self, prefix: &str) -> FolderResult<Vec<SharedFile>> {
        self.count();
        self.disk.list(prefix)
    }
    fn copy(&self, name: &str, destination: &Path) -> FolderResult<Copied> {
        self.count();
        self.disk.copy(name, destination)
    }
    fn put(&self, file: &Path, name: &str) -> FolderResult<()> {
        self.count();
        self.disk.put(file, name)
    }
    fn delete(&self, name: &str) -> FolderResult<()> {
        self.count();
        self.disk.delete(name)
    }
    fn wait(&self, _: Duration) {}
}

/// It does nothing when it is run as a test.
#[test]
fn child() {
    let (Ok(library), Ok(folder), Ok(after)) =
        (std::env::var("KORO_TEST_LIBRARY"), std::env::var("KORO_TEST_FOLDER"), std::env::var("KORO_TEST_AFTER"))
    else {
        return;
    };
    let library = Library::open(Path::new(&library)).unwrap();
    let folder = Killing { disk: DiskFolder::new(folder), left: AtomicUsize::new(after.parse().unwrap()) };
    let FolderState::Library(id) = look(&folder.disk).unwrap() else { panic!() };
    let options = Options {
        library: id,
        device_name: "killed".into(),
        syncs_audio: true,
        patience: Duration::from_millis(20),
        wish: None,
    };
    sync(&library, &folder, &options, &Silent).unwrap();
    println!("result: done");
}

#[test]
fn a_sync_that_was_killed_anywhere_is_done_by_the_next() {
    let (folder, mac, mut phone) = pair();
    let mine = mac.add_named_folder("Mine");
    mac.import();
    let entry = mac.add_text(mine, "one two");
    mac.add_audio(entry, "sound", false);
    phone.add_audio(phone.add_text(phone.add_named_folder("The phone's"), "three"), "another", true);
    mac.sync(&folder);
    let (state, shared) = (phone.state(), tempfile::tempdir().unwrap());
    copy_folder(folder.root.path(), shared.path());
    for after in 0.. {
        // Every time from the same beginning.
        phone.go_back(Some(state.path()));
        phone.library = None;
        std::fs::remove_dir_all(folder.root.path()).unwrap();
        copy_folder(shared.path(), folder.root.path());
        let run = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "tests::killed::child", "--nocapture"])
            .env("KORO_TEST_LIBRARY", phone.root.path().join("library"))
            .env("KORO_TEST_FOLDER", folder.root.path())
            .env("KORO_TEST_AFTER", after.to_string())
            .output()
            .unwrap();
        let is_done = String::from_utf8_lossy(&run.stdout).contains("result: done");
        assert_eq!(is_done, run.status.success());
        phone.library = Some(Library::open(&phone.root.path().join("library")).unwrap());
        let device = phone.sync_device().unwrap();
        settle(&folder, &[&mac, &phone]);
        phone.check();
        assert_same(&[&mac, &phone]);
        assert_eq!(phone.sound(entry).as_deref(), Some("sound"));
        assert_eq!(phone.sync_device().unwrap(), device, "it knows what it published, after {after} calls");
        assert_eq!(folder.manifests(&phone).len(), 1);
        mac.check();
        if is_done {
            assert!(after > 10);
            return;
        }
    }
}
