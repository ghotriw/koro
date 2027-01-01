//! What a device puts in the folder.

use super::*;
use std::sync::Arc;

#[test]
fn an_unchanged_library_is_published_once() {
    let (folder, mac, phone) = pair();
    mac.import();
    assert!(mac.sync(&folder).has_published);
    assert!(!mac.sync(&folder).has_published);
    settle(&folder, &[&mac, &phone]);
    let before = folder.names("");
    settle(&folder, &[&mac, &phone]);
    assert_eq!(folder.names(""), before);
}

#[test]
fn a_device_leaves_only_its_latest_manifest() {
    let (folder, mac, phone) = pair();
    let mine = mac.add_named_folder("Mine");
    phone.sync(&folder);
    for body in ["one", "two", "three"] {
        mac.add_text(mine, body);
        mac.sync(&folder);
        assert_eq!(folder.manifests(&mac).len(), 1);
        assert_eq!(folder.manifests(&phone).len(), 1);
    }
}

#[test]
fn objects_come_before_the_manifest_and_are_put_once() {
    let (folder, mac, _) = pair();
    let mine = mac.add_named_folder("Mine");
    mac.import();
    mac.add_audio(mac.add_text(mine, "one two"), "sound", false);
    mac.sync(&folder);
    let put = std::mem::take(&mut *folder.put.lock().unwrap());
    let is_manifest = |name: &&String| name.starts_with("devices/");
    assert_eq!(put.iter().filter(is_manifest).count(), 1);
    assert!(put.last().unwrap().starts_with("devices/"));
    mac.add_text(mine, "another");
    mac.sync(&folder);
    assert_eq!(folder.put.lock().unwrap().len(), 2);
}

#[test]
fn a_place_read_to_is_published() {
    let (folder, mac, phone) = pair();
    let entry = mac.add_text(mac.add_named_folder("Mine"), "one two three");
    settle(&folder, &[&mac, &phone]);
    let text = mac.entry(entry).unwrap().text;
    // Only noted, not stored.
    mac.note(&[Progress::Read { entry, offset: 4, text }]).unwrap();
    assert!(mac.sync(&folder).has_published);
    phone.sync(&folder);
    assert_eq!(phone.entry(entry).unwrap().place, Some(4));
}

#[test]
fn an_interrupted_publication_names_nothing_and_the_next_goes_on() {
    let (folder, mac, phone) = pair();
    mac.import();
    folder.refused.lock().unwrap().insert("devices/".into());
    assert!(matches!(mac.try_sync(&folder), Err(Error::Folder(FolderError::Full))));
    assert!(!folder.names("objects/").is_empty() && folder.names("devices/").is_empty());
    folder.refused.lock().unwrap().clear();
    phone.sync(&folder);
    assert!(phone.folders().unwrap().is_empty());
    folder.put.lock().unwrap().clear();
    assert!(mac.sync(&folder).has_published);
    assert_eq!(folder.put.lock().unwrap().len(), 1);
    // The one that was noted and never came is no reason for another ID.
    assert_eq!(folder.manifests(&mac).len(), 1);
}

#[test]
fn a_change_during_the_publication_never_names_what_is_not_there() {
    let (folder, mac, phone) = pair();
    let mac = Arc::new(mac);
    let mine = mac.add_named_folder("Mine");
    let entries = [mac.add_text(mine, "one"), mac.add_text(mine, "two")];
    let (device, is_done) = (mac.clone(), AtomicBool::new(false));
    *folder.before_put.lock().unwrap() = Some(Box::new(move |_| {
        if !is_done.swap(true, Ordering::Relaxed) {
            entries.iter().for_each(|entry| device.rewrite(*entry, &format!("new text {entry}")));
        }
    }));
    let outcome = mac.sync(&folder);
    assert!(outcome.left_out.is_empty());
    assert!(phone.sync(&folder).is_complete());
    assert_eq!(phone.markdown(entries[1]).unwrap(), format!("new text {}", entries[1]));
    *folder.before_put.lock().unwrap() = None;
}

#[test]
fn files_lost_from_the_folder_are_put_again() {
    let (folder, mac, phone) = pair();
    mac.import();
    mac.sync(&folder);
    for name in folder.names("objects/") {
        folder.disk.delete(&name).unwrap();
    }
    assert!(!phone.sync(&folder).is_complete());
    assert!(!mac.sync(&folder).has_published);
    assert!(phone.sync(&folder).is_complete());
    assert_same(&[&mac, &phone]);
}

#[test]
fn a_lost_manifest_is_published_again() {
    let (folder, mac, phone) = pair();
    mac.import();
    mac.sync(&folder);
    let device = mac.sync_device().unwrap();
    folder.disk.delete(&folder.manifests(&mac)[0]).unwrap();
    assert!(mac.sync(&folder).has_published);
    phone.sync(&folder);
    assert_same(&[&mac, &phone]);
    assert_eq!(mac.sync_device().unwrap(), device);
}

#[test]
fn a_damaged_file_is_put_again_by_the_device_that_has_it() {
    for bytes in ["cut", "one two thre_"] {
        let (folder, mac, phone) = pair();
        let entry = mac.add_text(mac.add_named_folder("Mine"), "one two three");
        mac.sync(&folder);
        let hash = mac.entry(entry).unwrap().source_hash;
        std::fs::write(folder.object(&hash), bytes).unwrap();
        // Nobody notices by itself.
        assert!(!mac.sync(&folder).has_published);
        let outcome = phone.sync(&folder);
        assert!(!outcome.is_complete() && outcome.has_published);
        mac.sync(&folder);
        assert!(phone.sync(&folder).is_complete());
        assert_eq!(phone.markdown(entry).unwrap(), "one two three");
        settle(&folder, &[&mac, &phone]);
    }
}

#[test]
fn a_damaged_manifest_is_published_anew() {
    let (folder, mac, phone) = pair();
    mac.import();
    mac.sync(&folder);
    let damaged = folder.manifests(&mac).remove(0);
    std::fs::write(folder.root.path().join(&damaged), "cut").unwrap();
    assert_eq!(phone.sync(&folder).devices[0].state, DeviceState::Damaged);
    assert!(phone.folders().unwrap().is_empty());
    assert!(mac.sync(&folder).has_published);
    assert!(!folder.names("").contains(&damaged));
    settle(&folder, &[&phone, &mac]);
    assert_same(&[&mac, &phone]);
}

#[test]
fn what_is_damaged_here_is_left_out_and_the_rest_is_published() {
    let (folder, mac, phone) = pair();
    let book = mac.import();
    let mine = mac.add_named_folder("Mine");
    mac.add_text(mine, "one");
    // An image of the book is gone from this device.
    let image = sha256_hex(&[1, 2, 3, 4, 5]);
    remove_named(&mac.root.path().join("library"), &image);
    let outcome = mac.sync(&folder);
    assert!(outcome.left_out.contains(&book));
    assert_eq!(outcome.left_out.len(), 3);
    phone.sync(&folder);
    assert_eq!(phone.titles(), ["Entry"]);
}

fn remove_named(folder: &Path, name: &str) {
    for item in std::fs::read_dir(folder).unwrap() {
        let path = item.unwrap().path();
        if path.is_dir() {
            remove_named(&path, name);
        } else if path.file_name().unwrap() == name {
            std::fs::remove_file(path).unwrap();
        }
    }
}

#[test]
fn a_sync_that_is_stopped_publishes_nothing() {
    struct Stops;
    impl SyncObserver for Stops {
        fn step(&self, step: Step) -> Pace {
            if matches!(step, Step::Publishing { .. }) { Pace::Stop } else { Pace::Go }
        }
    }
    let (folder, mac, _) = pair();
    mac.import();
    let result = sync(&mac, &folder, &mac.options(&folder), &Stops);
    assert!(matches!(result, Err(Error::Cancelled)));
    assert!(folder.names("devices/").is_empty());
}

#[test]
fn a_damaged_file_that_is_not_here_yet_is_repaired_once_it_is() {
    for (times, is_repaired) in [(2, true), (FOR_EVER, false)] {
        let (folder, mac, phone) = pair();
        let entry = mac.add_text(mac.add_named_folder("Mine"), "one two three");
        mac.sync(&folder);
        let hash = mac.entry(entry).unwrap().source_hash;
        std::fs::write(folder.object(&hash), "cut").unwrap();
        phone.sync(&folder);
        folder.delay(&hash, times);
        assert_eq!(mac.sync(&folder).is_complete(), is_repaired);
        folder.bring_all();
        assert!(mac.sync(&folder).is_complete());
        assert!(phone.sync(&folder).is_complete());
        assert_eq!(phone.markdown(entry).unwrap(), "one two three");
        let outcomes = settle(&folder, &[&mac, &phone]);
        assert!(outcomes.iter().all(Outcome::is_complete));
    }
}

#[test]
fn an_earlier_manifest_that_cannot_be_deleted_is_no_failure() {
    let (folder, mac, phone) = pair();
    let mine = mac.add_named_folder("Mine");
    mac.sync(&folder);
    mac.add_text(mine, "one");
    folder.keeps.store(true, Ordering::Relaxed);
    assert!(mac.sync(&folder).has_published);
    assert_eq!(folder.manifests(&mac).len(), 2);
    phone.sync(&folder);
    assert_eq!(phone.titles(), ["Entry"]);
    folder.keeps.store(false, Ordering::Relaxed);
    assert!(!mac.sync(&folder).has_published);
    assert_eq!(folder.manifests(&mac).len(), 1);
}
