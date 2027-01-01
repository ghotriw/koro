//! Deleting what nobody needs, forgetting a device, and syncs with little time.

use super::*;

const HOUR: i64 = 3_600_000;

fn now() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as i64
}

fn objects(folder: &Shared) -> HashSet<String> {
    let hash = |name: String| crate::layout::parse_object(&name).unwrap().to_owned();
    folder.names("objects/").into_iter().map(hash).collect()
}

fn needed(devices: &[&Device]) -> HashSet<String> {
    devices.iter().flat_map(|device| device.manifest().unwrap().objects()).map(|object| object.hash).collect()
}

/// As if the device had seen these objects unneeded twice a day for so long, until `ago`.
fn looked(device: &Device, folder: &Shared, hashes: &HashSet<String>, days: i64, ago: i64) {
    let FolderState::Library(shared) = look(folder).unwrap() else { panic!() };
    for half in (0..=days * 2).rev() {
        device.watch_unneeded(shared, hashes, Time(now() - ago - half * 12 * HOUR)).unwrap();
    }
}

fn space(outcome: &Outcome) -> Space {
    outcome.space.expect("everything is known")
}

#[test]
fn objects_stay_while_any_device_names_them_and_then_for_a_week() {
    let (folder, mac, phone) = pair();
    let book = mac.import();
    let kept = mac.add_text(mac.add_named_folder("Mine"), "one two");
    mac.add_audio(kept, "speech", false);
    settle(&folder, &[&mac, &phone]);
    let all = objects(&folder);
    // Everything is needed, the images of the book too.
    let outcome = mac.sync_and(&folder, Wish::CleanUp);
    assert!(space(&outcome).unneeded == 0 && space(&outcome).total > 0);
    assert!(objects(&folder) == all && all.len() > 6);

    mac.delete_folder(book, mac.folder(book).unwrap().members).unwrap();
    // The phone does not know yet, and still names it.
    assert_eq!(space(&mac.sync_and(&folder, Wish::CleanUp)).unneeded, 0);
    settle(&folder, &[&phone, &mac]);
    assert!(space(&mac.sync(&folder)).unneeded > 0);
    assert_eq!(objects(&folder), all);

    let unneeded: HashSet<_> = all.difference(&needed(&[&mac, &phone])).cloned().collect();
    // Not long enough.
    looked(&mac, &folder, &unneeded, 6, 1);
    mac.sync(&folder);
    assert_eq!(objects(&folder), all);
    // Long enough, but nobody looked for two days: what names them may just be arriving.
    looked(&mac, &folder, &unneeded, 8, 48 * HOUR);
    mac.sync(&folder);
    assert_eq!(objects(&folder), all);
    looked(&mac, &folder, &unneeded, 8, 1);
    assert_eq!(space(&mac.sync(&folder)).unneeded, 0);
    assert_eq!(objects(&folder), &all - &unneeded);

    // The rest is whole: another device gets it.
    let other = Device::new();
    assert!(other.sync(&folder).is_complete());
    assert_eq!(other.sound(kept).as_deref(), Some("speech"));
}

#[test]
fn the_week_starts_over_when_an_object_is_needed_again() {
    let (folder, mac, _) = pair();
    let (a, b) = ("a".to_owned(), "b".to_owned());
    let both = HashSet::from([a.clone(), b.clone()]);
    looked(&mac, &folder, &both, 5, 48 * HOUR);
    let FolderState::Library(shared) = look(&folder).unwrap() else { panic!() };
    let look = |hashes: &HashSet<String>, ago| mac.watch_unneeded(shared, hashes, Time(now() - ago)).unwrap();
    look(&[b.clone()].into(), 36 * HOUR);
    look(&both, 24 * HOUR);
    look(&both, HOUR);
    let (known, due) = look(&both, 0);
    assert!(known == both && due == [b.clone()].into());
    // A clock that was set back, and then is right again.
    assert!(look(&both, 90 * 24 * HOUR).1.is_empty());
    // In another shared library nothing is known of them.
    let (known, due) = mac.watch_unneeded(Uuid::new_v4(), &both, Time(now())).unwrap();
    assert!(known.is_empty() && due.is_empty());
}

#[test]
fn the_user_need_not_wait_and_a_mistake_heals() {
    let (folder, mac, phone) = pair();
    let mine = mac.add_named_folder("Mine");
    let gone = mac.add_text(mine, "gone");
    mac.add_audio(gone, "other speech", false);
    let kept = mac.add_audio(mac.add_text(mine, "one two"), "speech", false);
    settle(&folder, &[&mac, &phone]);
    mac.delete_entry(gone).unwrap();
    mac.sync(&folder);
    phone.sync(&folder);
    let before = objects(&folder);
    // Only what the user was shown: another device can have put the rest a moment ago.
    assert!(space(&mac.sync_and(&folder, Wish::CleanUp)).unneeded > 0);
    assert_eq!(objects(&folder), before);
    assert_eq!(space(&mac.sync_and(&folder, Wish::CleanUp)).unneeded, 0);
    assert_eq!(objects(&folder), needed(&[&mac]));

    // Deleted although it is needed: whoever has it puts it back.
    std::fs::remove_file(folder.object(&kept)).unwrap();
    phone.sync(&folder);
    assert!(objects(&folder).contains(&kept));
}

#[test]
fn nothing_is_deleted_while_it_is_not_known_what_is_needed() {
    let (folder, mac, phone) = pair();
    phone.add_text(phone.add_named_folder("The phone's"), "one");
    let stray = sha256_hex(b"stray");
    let put = || {
        std::fs::create_dir_all(folder.object(&stray).parent().unwrap()).unwrap();
        std::fs::write(folder.object(&stray), "stray").unwrap();
    };
    put();
    settle(&folder, &[&mac, &phone]);
    // Its manifest is not here, or damaged.
    folder.delay("devices/", FOR_EVER);
    assert_eq!(mac.sync_and(&folder, Wish::CleanUp).space, None);
    folder.bring_all();
    let manifest = folder.root.path().join(folder.manifests(&phone).remove(0));
    let whole = std::fs::read(&manifest).unwrap();
    std::fs::write(&manifest, "damaged").unwrap();
    assert_eq!(mac.sync_and(&folder, Wish::CleanUp).space, None);
    std::fs::write(&manifest, whole).unwrap();
    assert!(objects(&folder).contains(&stray));
    mac.sync_and(&folder, Wish::CleanUp);
    assert!(!objects(&folder).contains(&stray));

    // Another one comes during the sync.
    put();
    mac.sync(&folder);
    phone.add_text(phone.folders().unwrap()[0].id, "two");
    mac.add_text(mac.folders().unwrap()[0].id, "three");
    let (phone, root) = (std::sync::Arc::new(phone), folder.root.path().to_owned());
    *folder.before_put.lock().unwrap() = Some(Box::new(move |name| {
        if name.starts_with("devices/") {
            phone.sync(&DiskFolder::new(&root));
        }
    }));
    assert_eq!(mac.sync_and(&folder, Wish::CleanUp).space, None);
    assert!(objects(&folder).contains(&stray));
}

#[test]
fn what_a_left_out_record_names_is_kept() {
    let (folder, mac, _) = pair();
    let book = mac.import();
    mac.sync(&folder);
    let all = objects(&folder);
    // An image is gone, here and in the folder.
    let images = mac.place_to_make("").parent().unwrap().join("Books").join(book.to_string());
    let image =
        std::fs::read_dir(images).unwrap().map(|file| file.unwrap()).find(|file| file.file_name().len() == 64).unwrap();
    std::fs::remove_file(image.path()).unwrap();
    std::fs::remove_file(folder.object(image.file_name().to_str().unwrap())).unwrap();
    for _ in 0..2 {
        assert!(!mac.sync_and(&folder, Wish::CleanUp).left_out.is_empty());
    }
    assert_eq!(objects(&folder).len(), all.len() - 1);
}

fn forget(device: &Device, anyway: bool) -> Wish {
    Wish::Forget { device: device.sync_device().unwrap(), anyway }
}

#[test]
fn a_device_is_forgotten_only_once_everything_it_shared_is_here_and_it_can_come_back() {
    let (folder, mac, phone) = pair();
    let theirs = phone.add_named_folder("The phone's");
    phone.add_audio(phone.add_text(theirs, "from the phone"), "speech", false);
    phone.sync(&folder);
    // Its text is not here yet.
    let text = sha256_hex(b"from the phone");
    folder.delay(&text, FOR_EVER);
    assert_eq!(mac.sync_and(&folder, forget(&phone, false)).kept, Some(Kept::HasMore));
    folder.bring_all();
    folder.delay("devices/", FOR_EVER);
    assert_eq!(mac.sync_and(&folder, forget(&phone, false)).kept, Some(Kept::Arriving));
    folder.bring_all();
    assert_eq!(folder.manifests(&phone).len(), 1);

    let outcome = mac.sync_and(&folder, forget(&phone, false));
    assert!(outcome.kept.is_none() && outcome.devices.is_empty() && outcome.space.is_some());
    assert!(folder.manifests(&phone).is_empty() && mac.titles().len() == 1);
    let before = objects(&folder);
    mac.sync_and(&folder, Wish::CleanUp);
    assert_eq!(objects(&folder), before);

    phone.add_text(theirs, "later");
    phone.sync(&folder);
    assert_eq!(mac.sync(&folder).devices.len(), 1);
    assert_eq!(mac.titles().len(), 2);
}

#[test]
fn a_device_that_cannot_be_read_is_forgotten_only_if_the_user_agrees() {
    let (folder, mac, phone) = pair();
    settle(&folder, &[&mac, &phone]);
    let manifest = folder.root.path().join(folder.manifests(&phone).remove(0));
    std::fs::write(manifest, "damaged").unwrap();
    assert_eq!(mac.sync_and(&folder, forget(&phone, false)).kept, Some(Kept::Unusable));
    assert_eq!(folder.manifests(&phone).len(), 1);
    let outcome = mac.sync_and(&folder, forget(&phone, true));
    assert!(outcome.kept.is_none() && outcome.devices.is_empty() && folder.manifests(&phone).is_empty());
}

#[test]
fn a_device_with_a_recording_of_its_own_is_forgotten_only_if_the_user_agrees() {
    let (folder, mac, phone) = pair();
    let entry = mac.add_text(mac.add_named_folder("Mine"), "one two");
    settle(&folder, &[&mac, &phone]);
    phone.add_audio(entry, "the phone's", true);
    std::thread::sleep(Duration::from_millis(5));
    // The later one: only the phone would tell of it.
    mac.add_audio(entry, "the Mac's", true);
    settle(&folder, &[&phone, &mac]);
    for (one, other) in [(&mac, &phone), (&phone, &mac)] {
        assert_eq!(one.sync_and(&folder, forget(other, false)).kept, Some(Kept::HasMore));
    }
    assert!(mac.sync_and(&folder, forget(&phone, true)).kept.is_none());
    assert!(folder.manifests(&phone).is_empty());
    assert_eq!(mac.sound(entry).as_deref(), Some("the Mac's"));
}

/// Its text goes with no word of the recording here, so the merge leaves the whole record.
#[test]
fn a_device_with_a_text_that_was_not_taken_is_forgotten_only_if_the_user_agrees() {
    let (folder, mac, phone) = pair();
    let entry = mac.add_text(mac.add_named_folder("Mine"), "one two");
    settle(&folder, &[&mac, &phone]);
    mac.add_audio(entry, "the Mac's", true);
    std::thread::sleep(Duration::from_millis(5));
    phone.rewrite(entry, "zzzz");
    phone.sync(&folder);
    let outcome = mac.sync_and(&folder, forget(&phone, false));
    assert!(outcome.blocked == [entry].into() && outcome.missing.is_empty());
    assert_eq!(outcome.kept, Some(Kept::HasMore));
    assert_eq!(folder.manifests(&phone).len(), 1);
}

/// It publishes once more right after its manifests were deleted, and names an object that is due.
#[test]
fn what_a_forgotten_device_publishes_meanwhile_is_needed() {
    let (folder, mac, phone) = pair();
    let mine = mac.add_named_folder("Mine");
    let gone = mac.add_text(mine, "gone");
    settle(&folder, &[&mac, &phone]);
    mac.delete_entry(gone).unwrap();
    settle(&folder, &[&mac, &phone]);
    let object = sha256_hex(b"gone");
    assert!(space(&mac.sync(&folder)).unneeded > 0);
    looked(&mac, &folder, &[object.clone()].into(), 8, 1);
    phone.add_text(mine, "gone");
    let (phone, disk) = (std::sync::Arc::new(phone), DiskFolder::new(folder.root.path()));
    let wish = forget(&phone, false);
    *folder.after_delete.lock().unwrap() = Some(Box::new(move |name| {
        if name.starts_with("devices/") {
            phone.sync(&disk);
        }
    }));
    let outcome = mac.sync_and(&folder, wish);
    assert!(outcome.kept.is_none() && outcome.space.is_none());
    assert!(objects(&folder).contains(&object));
}

/// The entry and its folder are deleted, and nothing is told of the notes.
#[test]
fn a_device_that_missed_a_deletion_can_be_forgotten() {
    for with_folder in [false, true] {
        let (folder, mac, phone) = pair();
        let mine = mac.add_named_folder("Mine");
        let entry = mac.add_text(mine, "one two");
        let text = mac.entry(entry).unwrap().text;
        mac.add_note(NewNote { entry, text, start_offset: 0, end_offset: 3, comment: "c".into() }).unwrap();
        let book = mac.import();
        settle(&folder, &[&mac, &phone]);
        assert_eq!(phone.notes(NotesScope::Entry(entry)).unwrap().len(), 1);
        if with_folder {
            mac.delete_folder(mine, mac.folder(mine).unwrap().members).unwrap();
            mac.delete_folder(book, mac.folder(book).unwrap().members).unwrap();
        } else {
            mac.delete_entry(entry).unwrap();
        }
        assert_eq!(mac.sync_and(&folder, forget(&phone, false)).kept, None);
        assert!(mac.entry(entry).is_err());
    }
}

/// The others still read it.
#[test]
fn what_an_earlier_manifest_names_stays_until_that_is_deleted() {
    let (folder, mac, phone) = pair();
    let gone = mac.add_text(mac.add_named_folder("Mine"), "gone");
    mac.sync(&folder);
    mac.delete_entry(gone).unwrap();
    folder.keeps.store(true, Ordering::Relaxed);
    for _ in 0..2 {
        assert_eq!(mac.sync_and(&folder, Wish::CleanUp).space, None);
    }
    assert_eq!(folder.manifests(&mac).len(), 2);
    folder.keeps.store(false, Ordering::Relaxed);
    assert!(phone.sync(&folder).is_complete());
    assert!(space(&mac.sync(&folder)).unneeded > 0);
    assert!(objects(&folder).contains(&sha256_hex(b"gone")));
}

struct Hurried;

impl SyncObserver for Hurried {
    fn step(&self, _: Step) -> Pace {
        Pace::Hurry
    }
}

/// The app is left: what is here is published, and nothing is waited for.
#[test]
fn a_hurried_sync_publishes_and_leaves_downloads_for_later() {
    let (folder, mac, phone) = pair();
    let mine = mac.add_named_folder("Mine");
    let entry = mac.add_text(mine, "one two");
    mac.add_audio(entry, "sound", false);
    mac.add_text(mine, "three");
    mac.sync(&folder);
    phone.add_named_folder("The phone's");
    folder.delay(&sha256_hex(b"three"), FOR_EVER);
    let options = Options { patience: Duration::from_secs(600), ..phone.options(&folder) };
    let started = std::time::Instant::now();
    let outcome = sync(&phone, &folder, &options, &Hurried).unwrap();
    assert!(started.elapsed() < Duration::from_secs(60));
    assert!(outcome.has_published && !outcome.is_complete() && outcome.space.is_none());
    assert!(phone.entry(entry).is_ok() && phone.sound(entry).is_none());
    folder.bring_all();
    assert!(phone.sync(&folder).is_complete());
    assert_eq!(phone.sound(entry).as_deref(), Some("sound"));
}

#[test]
fn only_what_another_device_published_is_new() {
    let (folder, mac, phone) = pair();
    settle(&folder, &[&mac, &phone]);
    let seen = others(&mac, &folder).unwrap();
    mac.add_named_folder("Mine");
    mac.sync(&folder);
    assert_eq!(others(&mac, &folder).unwrap(), seen);
    phone.sync(&folder);
    assert!(!others(&mac, &folder).unwrap().is_subset(&seen));
}

/// Goes into the background once it has asked for some audio.
struct Leaves(std::sync::atomic::AtomicBool);

impl SyncObserver for Leaves {
    fn step(&self, _: Step) -> Pace {
        if self.0.load(Ordering::Relaxed) { Pace::Hurry } else { Pace::Go }
    }
}

#[test]
fn no_more_audio_is_asked_for_once_it_hurries() {
    let (folder, mac, phone) = pair();
    let mine = mac.add_named_folder("Mine");
    for number in 0..5 {
        mac.add_audio(mac.add_text(mine, &format!("one {number}")), &format!("sound {number}"), false);
    }
    mac.sync(&folder);
    let sounds: HashSet<_> = (0..5).map(|n| sha256_hex(format!("sound {n}").as_bytes())).collect();
    let leaves = std::sync::Arc::new(Leaves(Default::default()));
    let (flag, wanted) = (leaves.clone(), sounds.clone());
    *folder.before_copy.lock().unwrap() = Some(Box::new(move |name| {
        if crate::layout::parse_object(name).is_some_and(|hash| wanted.contains(hash)) {
            flag.0.store(true, Ordering::Relaxed);
        }
    }));
    folder.asked.lock().unwrap().clear();
    let outcome = sync(&phone, &folder, &phone.options(&folder), &*leaves).unwrap();
    let asked = folder.asked.lock().unwrap().clone();
    assert_eq!(asked.iter().filter(|name| sounds.iter().any(|hash| name.ends_with(hash))).count(), 1);
    assert!(outcome.has_published && outcome.missing.len() == 4);

    // Audio that another device found damaged is not looked at either.
    phone.sync(&folder);
    change_damaged(&folder, &mac, &sounds);
    folder.asked.lock().unwrap().clear();
    let outcome = sync(&phone, &folder, &phone.options(&folder), &Hurried).unwrap();
    let asked = folder.asked.lock().unwrap().clone();
    assert!(!asked.iter().any(|name| sounds.iter().any(|hash| name.ends_with(hash))));
    assert_eq!(outcome.missing.len(), 5);
}

fn change_damaged(folder: &Shared, device: &Device, damaged: &HashSet<String>) {
    super::taking::change_manifest(folder, device, |theirs| theirs.damaged = damaged.iter().cloned().collect());
}
