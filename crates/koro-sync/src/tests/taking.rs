//! What a device takes from the folder, and what becomes of a library that was lost or copied.

use super::*;
use crate::manifest::{DeviceManifest, Unreadable};

#[test]
fn a_book_arrives_whole_with_its_cover() {
    let (folder, mac, phone) = pair();
    mac.import();
    mac.sync(&folder);
    assert!(phone.sync(&folder).is_complete());
    assert_same(&[&mac, &phone]);
    phone.check();
    folder.asked.lock().unwrap().clear();
    phone.sync(&folder);
    assert!(folder.asked.lock().unwrap().iter().all(|name| name.starts_with("devices/")));
}

#[test]
fn what_comes_late_holds_back_only_its_own_record() {
    let (folder, mac, phone) = pair();
    let mine = mac.add_named_folder("Mine");
    let (one, two) = (mac.add_text(mine, "one"), mac.add_text(mine, "two"));
    mac.sync(&folder);
    let late = mac.entry(two).unwrap().source_hash;
    folder.delay(&late, FOR_EVER);
    let outcome = phone.sync(&folder);
    assert_eq!(outcome.missing, [Need { is_audio: false, hash: late }].into());
    assert!(phone.entry(one).is_ok() && phone.entry(two).is_err());
    folder.bring_all();
    assert!(phone.sync(&folder).is_complete());
    assert!(phone.entry(two).is_ok());
}

#[test]
fn what_comes_soon_is_waited_for() {
    let (folder, mac, phone) = pair();
    mac.import();
    mac.sync(&folder);
    folder.delay("objects/", 5);
    folder.delay("devices/", 3);
    assert!(phone.sync(&folder).is_complete());
    assert_same(&[&mac, &phone]);
}

#[test]
fn a_manifest_that_is_not_here_is_reported() {
    let (folder, mac, phone) = pair();
    mac.import();
    mac.sync(&folder);
    folder.delay("devices/", FOR_EVER);
    let outcome = phone.sync(&folder);
    assert!(!outcome.is_complete());
    assert_eq!((outcome.devices[0].state, &outcome.devices[0].name), (DeviceState::Coming, &None));
}

#[test]
fn audio_comes_after_the_texts() {
    let (folder, mac, phone) = pair();
    let entry = mac.add_text(mac.add_named_folder("Mine"), "one two");
    let hash = mac.add_audio(entry, "sound", false);
    mac.sync(&folder);
    folder.delay(&hash, FOR_EVER);
    let outcome = phone.sync(&folder);
    assert_eq!(outcome.missing, [Need { is_audio: true, hash }].into());
    assert_eq!(phone.entry(entry).unwrap().audio, AudioState::Missing);
    folder.bring_all();
    assert!(phone.sync(&folder).is_complete());
    assert_eq!(phone.sound(entry).as_deref(), Some("sound"));
    settle(&folder, &[&mac, &phone]);
}

#[test]
fn removed_audio_goes_everywhere() {
    for is_recording in [false, true] {
        let (folder, mac, phone) = pair();
        let entry = mac.add_text(mac.add_named_folder("Mine"), "one two");
        let hash = mac.add_audio(entry, "sound", is_recording);
        settle(&folder, &[&mac, &phone]);
        phone.remove_audio(&[AgreedAudio { entry, hash, is_recording }], None).unwrap();
        settle(&folder, &[&phone, &mac]);
        assert_eq!(mac.entry(entry).unwrap().audio, AudioState::None);
        assert_same(&[&mac, &phone]);
    }
}

#[test]
fn with_audio_off_none_is_put_and_none_is_reported_as_on_its_way() {
    let (folder, mut mac, phone) = pair();
    mac.syncs_audio = false;
    let entry = mac.add_text(mac.add_named_folder("Mine"), "one two");
    let hash = mac.add_audio(entry, "sound", false);
    mac.sync(&folder);
    assert!(!folder.object(&hash).exists());
    assert!(phone.sync(&folder).is_complete());
    assert_eq!(phone.entry(entry).unwrap().audio, AudioState::Missing);
    mac.syncs_audio = true;
    assert!(mac.sync(&folder).has_published);
    phone.sync(&folder);
    assert_eq!(phone.sound(entry).as_deref(), Some("sound"));
}

#[test]
fn with_audio_off_missing_audio_is_not_fetched_and_replaced_audio_is() {
    let (folder, mac, mut phone) = pair();
    phone.syncs_audio = false;
    let mine = mac.add_named_folder("Mine");
    let (old, new) = (mac.add_text(mine, "one two"), mac.add_text(mine, "three"));
    mac.sync(&folder);
    phone.sync(&folder);
    phone.add_audio(old, "on the phone", false);
    phone.sync(&folder);
    // The phone does not share its audio, so the Mac has only the record of it.
    mac.sync(&folder);
    assert_eq!(mac.entry(old).unwrap().audio, AudioState::Missing);
    let replacing = mac.add_audio(old, "on the Mac", false);
    mac.add_audio(new, "never here", false);
    mac.rename(old, "Renamed");
    mac.sync(&folder);

    folder.delay(&replacing, FOR_EVER);
    let outcome = phone.sync(&folder);
    assert_eq!(outcome.missing, [Need { is_audio: true, hash: replacing }].into());
    assert_eq!(phone.sound(old).as_deref(), Some("on the phone"));
    folder.bring_all();
    assert!(phone.sync(&folder).is_complete());
    assert_eq!(phone.sound(old).as_deref(), Some("on the Mac"));
    assert_eq!(phone.entry(old).unwrap().title, "Renamed");
    assert_eq!(phone.entry(new).unwrap().audio, AudioState::Missing);
}

#[test]
fn a_deletion_reaches_a_device_that_was_away_and_its_old_manifest_brings_nothing_back() {
    let (folder, mac, phone) = pair();
    let mine = mac.add_named_folder("Mine");
    let entry = mac.add_text(mine, "one");
    settle(&folder, &[&mac, &phone]);
    mac.delete_entry(entry).unwrap();
    mac.sync(&folder);
    mac.sync(&folder);
    assert!(mac.entry(entry).is_err());
    phone.sync(&folder);
    assert!(phone.entry(entry).is_err());
}

#[test]
fn two_recordings_of_one_entry_stay_and_are_named_where_the_later_one_is_refused() {
    let (folder, mac, phone) = pair();
    let entry = mac.add_text(mac.add_named_folder("Mine"), "one two");
    settle(&folder, &[&mac, &phone]);
    mac.add_audio(entry, "the Mac's", true);
    // At another moment: of one and the same the greater hash would decide.
    std::thread::sleep(Duration::from_millis(5));
    phone.add_audio(entry, "the phone's", true);
    let outcomes: [Outcome; 2] = settle(&folder, &[&mac, &phone]).try_into().unwrap();
    assert_eq!(outcomes.map(|outcome| outcome.blocked), [[entry].into(), [].into()]);
    assert_eq!(mac.sound(entry).as_deref(), Some("the Mac's"));
    assert_eq!(phone.sound(entry).as_deref(), Some("the phone's"));
}

/// A manifest of `device` as it is in the folder, changed and put in place of the one there.
pub fn change_manifest(folder: &Shared, device: &Device, change: impl FnOnce(&mut DeviceManifest)) {
    let name = folder.manifests(device).remove(0);
    let path = folder.root.path().join(&name);
    let mut manifest = DeviceManifest::read(&path).unwrap().unwrap();
    std::fs::remove_file(&path).unwrap();
    change(&mut manifest);
    manifest.write(&path).unwrap();
    let hash = sha256_hex(&std::fs::read(&path).unwrap());
    std::fs::rename(&path, path.with_file_name(format!("{hash}.gz"))).unwrap();
}

#[test]
fn a_device_of_another_format_is_left_out_and_stops_nobody() {
    for (sync, is_newer) in [(2, true), (0, false)] {
        let (folder, mac, phone) = pair();
        let (mac_folder, tablet) = (mac.add_named_folder("The Mac's"), Device::new());
        tablet.add_named_folder("The tablet's");
        mac.sync(&folder);
        tablet.sync(&folder);
        change_manifest(&folder, &tablet, |manifest| manifest.header.format.sync = sync);
        let outcome = phone.sync(&folder);
        assert!(phone.folder(mac_folder).is_ok());
        assert_eq!(phone.folders().unwrap().len(), 1);
        let state = DeviceState::OtherFormat { is_newer };
        let seen = outcome.devices.iter().find(|device| device.state == state).unwrap();
        assert_eq!(seen.id, tablet.sync_device().unwrap());
        assert!(seen.name.is_some() && outcome.is_complete() && outcome.has_published);
    }
}

#[test]
fn a_manifest_of_another_library_or_device_is_not_taken() {
    let changes: [fn(&mut DeviceManifest); 2] =
        [|theirs| theirs.header.library = Uuid::new_v4(), |theirs| theirs.header.device = Uuid::new_v4()];
    for change in changes {
        let (folder, mac, phone) = pair();
        mac.add_named_folder("Mine");
        mac.sync(&folder);
        change_manifest(&folder, &mac, change);
        assert_eq!(phone.sync(&folder).devices[0].state, DeviceState::Damaged);
        assert!(phone.folders().unwrap().is_empty());
    }
}

#[test]
fn a_manifest_that_names_a_record_twice_is_damaged() {
    let (folder, mac, _) = pair();
    mac.add_named_folder("Mine");
    mac.sync(&folder);
    let path = folder.root.path().join(folder.manifests(&mac).remove(0));
    let manifest = DeviceManifest::read(&path).unwrap().unwrap();
    let json = serde_json::to_string(&manifest).unwrap();
    let start = json.find(r#""folders":["#).unwrap() + 11;
    let end = json.find(r#"],"entries""#).unwrap();
    let twice = format!("{},{}{}", &json[..end], &json[start..end], &json[end..]);
    for (text, is_read) in
        [(json.clone(), true), (twice, false), (json.replace(r#""version":0"#, r#""version":-1"#), false)]
    {
        let mut file = flate2::write::GzEncoder::new(vec![], flate2::Compression::fast());
        file.write_all(text.as_bytes()).unwrap();
        std::fs::write(&path, file.finish().unwrap()).unwrap();
        let read = DeviceManifest::read(&path).unwrap();
        assert!(if is_read { read.is_ok() } else { matches!(read, Err(Unreadable::Damaged)) });
    }
}

#[test]
fn a_library_that_was_started_over_gets_everything_back() {
    let (folder, mut mac, phone) = pair();
    mac.import();
    let entry = mac.add_text(mac.add_named_folder("Mine"), "one two");
    mac.add_audio(entry, "sound", true);
    mac.sync(&folder);
    let (before, device) = (mac.manifest().unwrap(), mac.sync_device().unwrap());
    mac.go_back(None);
    // What does not come now is still named by the manifest it published before.
    folder.delay("objects/", FOR_EVER);
    assert!(!mac.sync(&folder).is_complete());
    folder.bring_all();
    assert!(mac.sync(&folder).is_complete());
    assert_eq!(mac.manifest().unwrap(), before);
    assert_eq!(mac.sound(entry).as_deref(), Some("sound"));
    assert_ne!(mac.sync_device().unwrap(), device);
    settle(&folder, &[&mac, &phone]);
    assert_same(&[&mac, &phone]);
}

#[test]
fn a_library_that_went_back_to_an_older_state_takes_another_id_and_loses_nothing() {
    let (folder, mut mac, _) = pair();
    let mine = mac.add_named_folder("Mine");
    let entry = mac.add_text(mine, "one");
    mac.sync(&folder);
    let (state, device) = (mac.state(), mac.sync_device().unwrap());
    mac.rewrite(entry, "the later text");
    mac.sync(&folder);
    mac.go_back(Some(state.path()));
    assert_eq!((mac.markdown(entry).unwrap(), mac.sync_device().unwrap()), ("one".into(), device));
    mac.sync(&folder);
    assert_eq!(mac.markdown(entry).unwrap(), "the later text");
    assert_ne!(mac.sync_device().unwrap(), device);
}

#[test]
fn two_copies_of_one_library_part_and_lose_nothing() {
    let (folder, mut mac, phone) = pair();
    let mine = mac.add_named_folder("Mine");
    mac.sync(&folder);
    let mut copy = Device::new();
    copy.go_back(Some(mac.state().path()));
    assert_eq!(copy.sync_device().unwrap(), mac.sync_device().unwrap());
    // Both publish without having seen the other: the folder of one is a copy made before.
    let apart = Shared::new();
    copy_folder(folder.root.path(), apart.root.path());
    mac.rename(mac.add_text(mine, "one"), "From the Mac");
    copy.rename(copy.add_text(mine, "two"), "From the copy");
    mac.sync(&folder);
    copy.sync(&apart);
    copy_folder(apart.root.path(), folder.root.path());

    // A third device takes what both say, whoever noticed first.
    phone.sync(&folder);
    assert_eq!(phone.titles(), ["From the Mac", "From the copy"]);
    settle(&folder, &[&mac, &copy, &phone]);
    assert_ne!(copy.sync_device().unwrap(), mac.sync_device().unwrap());
    assert_same(&[&mac, &copy, &phone]);
    assert_eq!(mac.titles().len(), 2);
}

#[test]
fn nothing_is_left_on_the_device_after_a_sync() {
    let (folder, mac, phone) = pair();
    mac.import();
    mac.sync(&folder);
    phone.sync(&folder);
    for device in [&mac, &phone] {
        assert_eq!(std::fs::read_dir(device.place_to_make("")).unwrap().count(), 0);
    }
}

#[test]
fn what_plays_stays_when_any_device_shared_what_replaces_it() {
    let (folder, mac, phone) = pair();
    let tablet = Device::new();
    let entry = mac.add_text(mac.add_named_folder("Mine"), "one two");
    mac.add_audio(entry, "old", false);
    settle(&folder, &[&mac, &phone, &tablet]);
    let hash = mac.add_audio(entry, "new", false);
    mac.sync(&folder);
    // The file is not listed for a while. The tablet has none, and says that the new one is not shared.
    let name = crate::layout::object(&hash).unwrap();
    folder.disk.delete(&name).unwrap();
    change_manifest(&folder, &tablet, |theirs| theirs.manifest = mac.manifest().unwrap());
    let outcome = phone.sync(&folder);
    assert_eq!(phone.sound(entry).as_deref(), Some("old"));
    assert!(!outcome.is_complete());
    mac.sync(&folder);
    assert!(phone.sync(&folder).is_complete());
    assert_eq!(phone.sound(entry).as_deref(), Some("new"));
}

#[test]
fn missing_audio_comes_though_only_this_device_names_it() {
    let (folder, mac, mut phone) = pair();
    phone.syncs_audio = false;
    let entry = mac.add_text(mac.add_named_folder("Mine"), "one two");
    mac.add_audio(entry, "sound", true);
    mac.sync(&folder);
    phone.sync(&folder);
    folder.disk.delete(&folder.manifests(&mac)[0]).unwrap();
    phone.syncs_audio = true;
    assert!(phone.sync(&folder).is_complete());
    assert_eq!(phone.sound(entry).as_deref(), Some("sound"));
}

#[test]
fn audio_that_several_devices_name_is_copied_once() {
    let (folder, mac, phone) = pair();
    let tablet = Device::new();
    let entry = mac.add_text(mac.add_named_folder("Mine"), "one two");
    let hash = mac.add_audio(entry, "sound", false);
    settle(&folder, &[&mac, &tablet]);
    folder.asked.lock().unwrap().clear();
    phone.sync(&folder);
    assert_eq!(phone.sound(entry).as_deref(), Some("sound"));
    assert_eq!(folder.asked.lock().unwrap().iter().filter(|name| name.contains(&hash)).count(), 1);
}

#[test]
fn audio_is_copied_here_a_few_files_at_a_time() {
    let (folder, mac, phone) = pair();
    let mine = mac.add_named_folder("Mine");
    let entries: Vec<_> = (0..40).map(|number| mac.add_text(mine, &format!("one {number}"))).collect();
    for sound in ["new", "replacing"] {
        let hashes: Vec<_> = entries
            .iter()
            .enumerate()
            .map(|(n, entry)| mac.add_audio(*entry, &format!("{sound} {n}"), false))
            .collect();
        mac.sync(&folder);
        let making = phone.place_to_make("");
        let most = std::sync::Arc::new(Mutex::new(0));
        let seen = most.clone();
        *folder.before_copy.lock().unwrap() = Some(Box::new(move |_| {
            let staged = std::fs::read_dir(&making).unwrap().map(|sync| sync.unwrap().path());
            let files = staged.flat_map(|sync| std::fs::read_dir(sync).unwrap()).map(|file| file.unwrap().path());
            let is_audio = |text: &String| text.starts_with(sound);
            let count = files.filter_map(|file| std::fs::read_to_string(file).ok()).filter(is_audio).count();
            let mut most = seen.lock().unwrap();
            *most = count.max(*most);
        }));
        assert!(phone.sync(&folder).is_complete());
        *folder.before_copy.lock().unwrap() = None;
        assert!((1..16).contains(&*most.lock().unwrap()), "{sound}: {}", most.lock().unwrap());
        for (entry, hash) in entries.iter().zip(hashes) {
            assert_eq!(sha256_hex(phone.sound(*entry).unwrap().as_bytes()), hash);
        }
    }
}

#[test]
fn a_manifest_on_its_way_is_not_forgotten_beside_another_that_cannot_be_read() {
    for late in [0, 1] {
        let (folder, mac, phone) = pair();
        mac.add_named_folder("Mine");
        mac.sync(&folder);
        let first = folder.manifests(&mac).remove(0);
        let second = format!("{}{}.gz", &first[..first.len() - 67], sha256_hex(b"other"));
        std::fs::write(folder.root.path().join(&second), "damaged").unwrap();
        // Whichever is listed first.
        let mut names = [first, second];
        names.sort();
        folder.delay(&names[late], FOR_EVER);
        std::fs::write(folder.root.path().join(&names[1 - late]), "damaged").unwrap();
        let outcome = phone.sync(&folder);
        assert_eq!(outcome.devices.len(), 1);
        assert!(!outcome.is_complete());
    }
}

#[test]
fn audio_whose_file_was_lost_here_comes_back() {
    let (folder, mac, phone) = pair();
    let mine = mac.add_named_folder("Mine");
    let (shared, unshared) = (mac.add_text(mine, "one two"), mac.add_text(mine, "three"));
    mac.add_audio(shared, "sound", true);
    settle(&folder, &[&mac, &phone]);
    let hash = mac.add_audio(unshared, "nowhere else", true);
    for entry in [shared, unshared] {
        let AudioState::Here(file) = mac.entry(entry).unwrap().audio else { panic!() };
        std::fs::remove_file(file).unwrap();
    }
    assert!(mac.sync(&folder).is_complete());
    assert_eq!(mac.sound(shared).as_deref(), Some("sound"));
    // Nobody has the other one, so the entry goes on saying that its file is lost.
    assert!(!folder.object(&hash).exists());
    assert_eq!(mac.track(unshared).unwrap().unwrap().audio, TrackAudio::Lost);
}

/// Otherwise its images would be needed by nobody.
#[test]
fn a_manifest_that_does_not_say_the_images_of_a_book_is_damaged() {
    let (folder, mac, phone) = pair();
    mac.import();
    mac.sync(&folder);
    change_manifest(&folder, &mac, |theirs| {
        let mut json = serde_json::to_value(&theirs.manifest).unwrap();
        json["book_images"] = serde_json::json!({});
        theirs.manifest = serde_json::from_value(json).unwrap();
    });
    let outcome = phone.sync(&folder);
    assert!(outcome.devices[0].state == DeviceState::Damaged && outcome.space.is_none());
}
