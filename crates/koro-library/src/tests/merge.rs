//! One device takes what another published: texts, audio, covers and books, some of which come late or not at all.

use std::cell::{Cell, RefCell};
use std::collections::{BTreeSet, HashSet};

use super::*;

/// The objects of a library, found as a sync folder would have them.
pub struct Shared<'a> {
    from: &'a Library,
    folder: TempDir,
    /// What is still on its way, or was never there.
    late: HashSet<String>,
    missing: HashSet<String>,
    damaged: HashSet<String>,
    asked: RefCell<Vec<String>>,
    /// Every third object is late, missing or damaged: which, depends on this number.
    pub unreliable: Option<u64>,
}

impl<'a> Shared<'a> {
    pub fn new(from: &'a Library) -> Self {
        let (late, missing, damaged) = Default::default();
        Self {
            from,
            folder: tempfile::tempdir().unwrap(),
            late,
            missing,
            damaged,
            asked: RefCell::default(),
            unreliable: None,
        }
    }

    fn bytes(&self, hash: &str) -> Option<Vec<u8>> {
        let (own, files) = (self.from, &self.from.files);
        own.read(|store| {
            let from_store = [
                "SELECT source FROM texts JOIN entries ON id = entry_id WHERE source_hash = ?",
                "SELECT words FROM timings JOIN entries ON id = entry_id WHERE audio ->> 'timings_hash' = ?",
                "SELECT CAST(data AS BLOB) FROM books JOIN folders ON id = folder_id WHERE book_data_hash = ?",
            ];
            for sql in from_store {
                let mut query = store.prepare(sql)?;
                if let Some(bytes) = query.query_map([hash], |row| row.get(0))?.next() {
                    return Ok(Some(bytes?));
                }
            }
            let entries = EntryRecord::all(store)?;
            let audio = entries.iter().find(|entry| entry.audio.as_ref().is_some_and(|audio| audio.hash == hash));
            let covers = FolderRecord::all(store)?;
            let cover = covers.iter().find(|folder| folder.cover_hash.as_deref() == Some(hash));
            let files = [
                audio.and_then(|entry| Some(files.audio.join(entry.audio_file.as_ref()?))),
                cover.and_then(|folder| Some(files.covers.join(folder.cover_file.as_ref()?))),
            ];
            let images = covers.iter().map(|folder| self.from.files.book(folder.id).join(hash));
            Ok(files.into_iter().flatten().chain(images).find_map(|path| std::fs::read(path).ok()))
        })
        .unwrap()
    }
}

impl Objects for Shared<'_> {
    fn find(&self, hash: &str) -> Object {
        self.asked.borrow_mut().push(hash.into());
        let chance = self.unreliable.map_or(9, |number| {
            (u64::from_str_radix(&hash[..8], 16).unwrap() ^ number).wrapping_mul(0x9E37_79B9_7F4A_7C15) >> 60
        });
        if chance < 2 {
            return if chance == 0 { Object::Coming } else { Object::Missing };
        }
        if self.late.contains(hash) {
            return Object::Coming;
        }
        let Some(bytes) = self.bytes(hash).filter(|_| !self.missing.contains(hash)) else { return Object::Missing };
        let path = self.folder.path().join(hash);
        std::fs::write(&path, if self.damaged.contains(hash) || chance == 2 { b"damaged".to_vec() } else { bytes })
            .unwrap();
        Object::Here(path)
    }
}

/// The manifest as it is after it was written and read, with all audio that is here shared.
pub fn published(library: &Library) -> Manifest {
    let mut manifest = library.manifest().unwrap();
    let entries = library.read(|store| EntryRecord::all(store)).unwrap();
    let here = entries.into_iter().filter(|entry| entry.audio_file.is_some());
    manifest.shared_audio = here.map(|entry| entry.audio.unwrap().0.hash).collect();
    serde_json::from_slice(&serde_json::to_vec(&manifest).unwrap()).unwrap()
}

/// `to` takes all that `from` has.
pub fn sync(from: &Library, to: &Library) -> BTreeSet<Need> {
    to.merge(&published(from), &Shared::new(from)).unwrap().needs
}

/// Two devices, whose clocks go on with every use.
struct Pair {
    mac: Fixture,
    phone: Fixture,
    now: Cell<i64>,
}

impl Pair {
    fn new() -> Self {
        Self { mac: library(), phone: library(), now: Cell::new(1_000) }
    }

    fn tick(&self) {
        self.now.set(self.now.get() + 1_000);
        self.mac.set_time(self.now.get());
        self.phone.set_time(self.now.get());
    }

    fn mac(&self) -> &Fixture {
        self.tick();
        &self.mac
    }

    fn phone(&self) -> &Fixture {
        self.tick();
        &self.phone
    }

    /// An entry that both have.
    fn entry(&self) -> Uuid {
        let entry = self.mac().new_entry(self.mac.new_folder("Mine", None), "one two three");
        self.to_phone();
        entry
    }

    fn to_phone(&self) {
        self.tick();
        assert_eq!(sync(&self.mac, &self.phone), BTreeSet::new());
    }

    fn to_mac(&self) {
        self.tick();
        assert_eq!(sync(&self.phone, &self.mac), BTreeSet::new());
    }

    /// Both know all of the other, and nothing is left to take.
    fn settle(&self) {
        for _ in 0..2 {
            self.to_phone();
            self.to_mac();
        }
        for (from, to) in [(&self.mac, &self.phone), (&self.phone, &self.mac)] {
            let recorder = recorder(to);
            self.tick();
            sync(from, to);
            assert!(recorder.0.lock().unwrap().is_empty(), "a merge of what is known changes nothing");
            to.set_observer(None);
        }
    }
}

fn install(device: &Fixture, entry: Uuid, name: &str, origin: AudioOrigin) {
    let text = device.entry(entry).unwrap().text;
    let audio = NewAudio { file: device.staged(name), origin, text, words: timings(1.0) };
    device.install_audio(entry, audio).unwrap();
}

/// What the audio file of the entry has in it.
fn heard(device: &Library, entry: Uuid) -> Option<String> {
    match device.entry(entry).unwrap().audio {
        AudioState::Here(path) => Some(std::fs::read_to_string(path).unwrap()),
        _ => None,
    }
}

fn audio_need(name: &str) -> BTreeSet<Need> {
    BTreeSet::from([Need { is_audio: true, hash: sha(name) }])
}

fn content_need(name: &str) -> BTreeSet<Need> {
    BTreeSet::from([Need { is_audio: false, hash: sha(name) }])
}

#[test]
fn a_library_comes_whole_and_nothing_is_taken_twice() {
    let pair = Pair::new();
    let (mac, phone) = (&pair.mac, &pair.phone);
    let folder = pair.mac().new_folder("Mine", None);
    mac.set_cover(folder, Some(b"cover")).unwrap();
    let entry = mac.new_entry(folder, "one two three");
    install(mac, entry, "speech", generated());
    mac.listen(entry, 1.5, None).unwrap();
    let text = mac.entry(entry).unwrap().text;
    mac.add_note(NewNote { entry, text, start_offset: 4, end_offset: 7, comment: "c".into() }).unwrap();
    let outer = mac.new_folder("Outer", None);
    mac.move_folder(folder, Some(outer)).unwrap();
    pair.settle();

    assert_eq!(phone.manifest().unwrap(), mac.manifest().unwrap());
    assert_eq!(phone.markdown(entry).unwrap(), "one two three");
    assert_eq!(heard(phone, entry).as_deref(), Some("speech"));
    assert_eq!(phone.start_time(entry).unwrap(), Some(1.5));
    assert_eq!(std::fs::read(phone.folder(folder).unwrap().cover.unwrap()).unwrap(), b"cover");
    assert_eq!(phone.notes_of(entry), mac.notes_of(entry));
}

/// The versions of the records say nothing about them, and they raise none.
#[test]
fn values_with_a_date_go_by_it_whatever_the_versions() {
    for mac_is_newer in [true, false] {
        let pair = Pair::new();
        let entry = pair.entry();
        let folder = pair.mac.entry(entry).unwrap().folder;
        let newer = if mac_is_newer { &pair.mac } else { &pair.phone };
        pair.tick();
        newer.change_folder(folder, properties("Mine"), properties("New"), None).unwrap();
        newer.edit_now(entry, Some("New"), None, false).unwrap();
        // The phone turns it off, and the mac on and off again earlier.
        let off = FolderProperties { continuous_playback: false, ..properties("Mine") };
        pair.phone().change_folder(folder, properties("Mine"), off, None).unwrap();
        pair.mac().set_finished(entry, true).unwrap();
        pair.phone().set_finished(entry, false).unwrap();
        pair.mac().set_last_entry(entry).unwrap();
        pair.settle();
        for device in [&pair.mac, &pair.phone] {
            let record = device.folder_record(folder);
            assert!(!record.continuous_playback.value && record.last_entry.value == Some(entry));
            assert_eq!((record.name.as_str(), record.version), ("New", 1));
            let record = device.entry_record(entry);
            assert_eq!((record.finished.value, record.title.as_str(), record.version), (None, "New", 1));
        }
    }
}

#[test]
fn a_record_waits_for_its_text_and_no_other_does() {
    let pair = Pair::new();
    let entry = pair.entry();
    let folder = pair.mac.entry(entry).unwrap().folder;
    pair.mac().edit_now(entry, Some("New"), Some("so one two three"), false).unwrap();
    let text = pair.mac.entry(entry).unwrap().text;
    pair.mac().add_note(NewNote { entry, text, start_offset: 7, end_offset: 10, comment: "c".into() }).unwrap();
    let added = pair.mac().new_entry(folder, "added");
    pair.mac().change_folder(folder, properties("Mine"), properties("New"), None).unwrap();

    let mut shared = Shared::new(&pair.mac);
    let hashes = ["so one two three", "added"].map(sha);
    shared.late.insert(hashes[0].clone());
    shared.damaged.insert(hashes[1].clone());
    let manifest = published(&pair.mac);
    let needs = pair.phone().merge(&manifest, &shared).unwrap().needs;
    assert_eq!(needs, hashes.map(|hash| Need { is_audio: false, hash }).into());
    let phone = &pair.phone;
    assert_eq!(phone.folder(folder).unwrap().name, "New");
    assert_eq!((phone.entry(entry).unwrap().title.as_str(), phone.entry_record(entry).version), ("Entry", 0));
    assert!(phone.notes_of(entry).is_empty() && phone.entry(added).is_err());

    pair.settle();
    assert_eq!(phone.notes_of(entry)[0].range, Some((7, 10)));
    assert_eq!(phone.markdown(added).unwrap(), "added");
}

#[test]
fn a_text_that_is_damaged_here_holds_back_only_its_entry() {
    let pair = Pair::new();
    let entry = pair.entry();
    let other = pair.mac().new_entry(pair.mac.entry(entry).unwrap().folder, "other");
    pair.to_phone();
    let damage = "UPDATE texts SET source = CAST('damaged' AS BLOB) WHERE entry_id = ?";
    pair.phone.change(|change| Ok(change.execute(damage, [entry])?)).unwrap();
    let text = pair.mac.entry(entry).unwrap().text;
    pair.mac().add_note(NewNote { entry, text, start_offset: 4, end_offset: 7, comment: "c".into() }).unwrap();
    for id in [entry, other] {
        pair.mac().edit_now(id, Some("New"), Some("new text"), false).unwrap();
    }
    pair.to_phone();
    assert_eq!(pair.phone.markdown(other).unwrap(), "new text");
    assert_eq!(pair.phone.entry(entry).unwrap().title, "Entry");
}

#[test]
fn an_edit_made_while_a_text_is_on_its_way_stays() {
    let pair = Pair::new();
    let entry = pair.entry();
    pair.mac().edit_now(entry, None, Some("theirs"), false).unwrap();
    let manifest = published(&pair.mac);
    let mut shared = Shared::new(&pair.mac);
    shared.late.insert(sha("theirs"));
    assert_eq!(pair.phone().merge(&manifest, &shared).unwrap().needs, content_need("theirs"));
    pair.phone().edit_now(entry, Some("Mine"), None, false).unwrap();
    pair.phone().edit_now(entry, Some("Mine!"), None, false).unwrap();
    shared.late.clear();
    pair.phone().merge(&manifest, &shared).unwrap();
    assert_eq!(pair.phone.entry(entry).unwrap().title, "Mine!");
    assert_eq!(pair.phone.markdown(entry).unwrap(), "one two three");
}

/// The place of the user and that of an open reader go with the text that another device changed.
#[test]
fn a_text_that_comes_moves_the_places_and_notes_in_it() {
    let pair = Pair::new();
    let entry = pair.entry();
    let phone = &pair.phone;
    let text = phone.entry(entry).unwrap().text;
    pair.phone().save_reading_place(entry, 8, &text).unwrap();
    let new = NewNote { entry, text: text.clone(), start_offset: 4, end_offset: 7, comment: "c".into() };
    pair.phone().add_note(new).unwrap();
    pair.mac().edit_now(entry, None, Some("two, one two three"), false).unwrap();
    pair.to_phone();
    assert_eq!(phone.entry(entry).unwrap().place, Some(13));
    assert_eq!(phone.current_offset(entry, 4, &text), Some(9));
    // "two" is there twice now: only the edit says which it is.
    assert_eq!(phone.notes_of(entry)[0].range, Some((9, 12)));
    pair.settle();
    assert_eq!(pair.mac.notes_of(entry)[0].range, Some((9, 12)));
    assert_eq!(pair.mac.entry(entry).unwrap().place, Some(13));
}

// Audio.

#[test]
fn new_audio_replaces_the_old_only_when_it_is_here_or_was_never_shared() {
    for is_shared in [true, false] {
        let pair = Pair::new();
        let entry = pair.entry();
        install(pair.mac(), entry, "old", generated());
        pair.settle();
        install(pair.mac(), entry, "new", generated());
        pair.mac().edit_now(entry, Some("New"), None, false).unwrap();
        let mut manifest = published(&pair.mac);
        if !is_shared {
            manifest.shared_audio.clear();
        }
        let mut shared = Shared::new(&pair.mac);
        // On its way, whatever the record says.
        shared.late.insert(sha("new"));
        assert_eq!(pair.phone().merge(&manifest, &shared).unwrap().needs, audio_need("new"));
        assert_eq!(heard(&pair.phone, entry).as_deref(), Some("old"));

        shared.late.clear();
        shared.missing.insert(sha("new"));
        assert_eq!(pair.phone().merge(&manifest, &shared).unwrap().needs, audio_need("new"));
        let taken = pair.phone.entry(entry).unwrap();
        if is_shared {
            assert_eq!((heard(&pair.phone, entry).as_deref(), taken.title.as_str()), (Some("old"), "Entry"));
        } else {
            assert_eq!((taken.audio, taken.title.as_str()), (AudioState::Missing, "New"));
            assert!(pair.phone.file_names().is_empty());
        }
        pair.settle();
        assert_eq!(heard(&pair.phone, entry).as_deref(), Some("new"));
        assert_eq!(pair.phone.file_names().len(), 1);
    }
}

#[test]
fn a_new_entry_comes_before_its_audio() {
    let pair = Pair::new();
    let entry = pair.mac().new_entry(pair.mac.new_folder("Mine", None), "one two three");
    install(pair.mac(), entry, "speech", generated());
    pair.mac().listen(entry, 2.2, None).unwrap();
    let manifest = published(&pair.mac);
    let mut shared = Shared::new(&pair.mac);
    shared.damaged.insert(sha("speech"));
    assert_eq!(pair.phone().merge(&manifest, &shared).unwrap().needs, audio_need("speech"));
    assert_eq!(pair.phone.entry(entry).unwrap().audio, AudioState::Missing);
    assert_eq!(pair.phone.entry(entry).unwrap().place, Some(8));
    pair.settle();
    assert_eq!(heard(&pair.phone, entry).as_deref(), Some("speech"));
}

/// The place stays at its word when the audio is another one.
#[test]
fn a_place_goes_from_the_old_audio_to_the_one_that_comes() {
    let pair = Pair::new();
    let entry = pair.entry();
    install(pair.mac(), entry, "old", generated());
    pair.settle();
    pair.phone().listen(entry, 1.4, None).unwrap();
    let text = pair.mac.entry(entry).unwrap().text;
    let audio = NewAudio { file: pair.mac.staged("new"), origin: generated(), text, words: timings(2.0) };
    pair.mac().install_audio(entry, audio).unwrap();
    pair.settle();
    for device in [&pair.mac, &pair.phone] {
        assert_eq!(device.start_time(entry).unwrap(), Some(2.0));
        assert_eq!(device.entry(entry).unwrap().place, Some(4));
    }
}

/// It may be the only copy: only its own deletion takes it away.
#[test]
fn a_recording_gives_way_only_to_its_deletion() {
    let pair = Pair::new();
    let entry = pair.entry();
    install(pair.mac(), entry, "mine", recording());
    for name in ["speech", "speech again"] {
        install(pair.phone(), entry, name, generated());
    }
    pair.settle();
    for device in [&pair.mac, &pair.phone] {
        assert_eq!(heard(device, entry).as_deref(), Some("mine"));
    }

    // Two recordings: each device keeps its own.
    let other = pair.mac().new_entry(pair.mac.entry(entry).unwrap().folder, "one two three");
    pair.settle();
    install(pair.mac(), other, "of the mac", recording());
    install(pair.phone(), other, "of the phone", recording());
    for _ in 0..2 {
        sync(&pair.mac, &pair.phone);
        sync(&pair.phone, &pair.mac);
    }
    assert_eq!(heard(&pair.mac, other).as_deref(), Some("of the mac"));
    assert_eq!(heard(&pair.phone, other).as_deref(), Some("of the phone"));

    pair.phone().edit_now(entry, None, Some("nothing left"), true).unwrap();
    sync(&pair.phone, &pair.mac);
    assert_eq!(pair.mac.entry(entry).unwrap().audio, AudioState::None);
    assert_eq!(pair.mac.markdown(entry).unwrap(), "nothing left");
}

/// Audio is made for a text that is edited elsewhere meanwhile. Speech goes, since it can be made again; a recording stays
/// with the new text.
#[test]
fn audio_never_wins_over_a_text_edited_elsewhere() {
    for is_recording in [true, false] {
        for audio_is_later in [true, false] {
            let pair = Pair::new();
            let entry = pair.entry();
            for installs in [!audio_is_later, audio_is_later] {
                if !installs {
                    pair.mac().edit_now(entry, None, Some("one two four"), false).unwrap();
                    continue;
                }
                // Twice: a higher version than the edit's too.
                install(pair.phone(), entry, "speech 0", generated());
                let origin = if is_recording { recording() } else { generated() };
                install(pair.phone(), entry, "speech 1", origin);
            }
            pair.settle();
            for device in [&pair.mac, &pair.phone] {
                assert_eq!(device.markdown(entry).unwrap(), "one two four");
                let record = device.entry_record(entry);
                assert_eq!(record.text_version, 1);
                assert_eq!(heard(device, entry).as_deref(), is_recording.then_some("speech 1"));
                let words = device.read(|store| record.words(store)).unwrap();
                assert_eq!(words.len(), if is_recording { 2 } else { 0 });
            }
        }
    }
}

#[test]
fn audio_dropped_by_an_edit_that_was_taken_back_is_dropped_here_too() {
    let pair = Pair::new();
    let entry = pair.entry();
    install(pair.mac(), entry, "speech", generated());
    pair.settle();
    for text in ["one", "one two three"] {
        pair.mac().edit_now(entry, None, Some(text), false).unwrap();
    }
    pair.settle();
    assert_eq!(pair.phone.entry(entry).unwrap().audio, AudioState::None);
    assert!(pair.phone.file_names().is_empty());
}

#[test]
fn a_cover_that_comes_late_is_asked_for_again_and_the_old_one_stays_meanwhile() {
    let pair = Pair::new();
    let folder = pair.mac().new_folder("Mine", None);
    pair.mac().set_cover(folder, Some(b"old")).unwrap();
    pair.settle();
    pair.mac().set_cover(folder, Some(b"new")).unwrap();
    pair.mac().change_folder(folder, properties("Mine"), properties("New"), None).unwrap();
    let mut shared = Shared::new(&pair.mac);
    shared.late.insert(sha("new"));
    let manifest = published(&pair.mac);
    let cover = |device: &Library| std::fs::read(device.folder(folder).unwrap().cover.unwrap()).unwrap();
    for _ in 0..2 {
        assert_eq!(pair.phone().merge(&manifest, &shared).unwrap().needs, content_need("new"));
        assert_eq!((pair.phone.folder(folder).unwrap().name.as_str(), cover(&pair.phone)), ("New", b"old".to_vec()));
        // What this device says meanwhile names the new cover, not the old.
        assert_eq!(pair.phone.manifest().unwrap().folders[0].cover_hash, Some(sha("new")));
    }
    pair.settle();
    assert_eq!((cover(&pair.phone), pair.phone.file_names().len()), (b"new".to_vec(), 1));

    // Another folder with the same cover needs no file, and one without a cover has none here either.
    let other = pair.mac().new_folder("Other", None);
    pair.mac().set_cover(other, Some(b"new")).unwrap();
    shared.missing.insert(sha("new"));
    shared.late.clear();
    assert!(pair.phone().merge(&published(&pair.mac), &shared).unwrap().needs.is_empty());
    pair.mac().set_cover(folder, None).unwrap();
    pair.settle();
    assert!(pair.phone.folder(folder).unwrap().cover.is_none() && pair.phone.folder(other).unwrap().cover.is_some());
}

// Books.

#[test]
fn a_book_comes_whole_with_its_notes_and_place_or_not_at_all() {
    let pair = Pair::new();
    let book = pair.mac().import(None).unwrap().folder;
    let chapters = pair.mac.entries(book).unwrap();
    let two = &chapters[1];
    pair.mac().save_reading_place(two.id, 5, &two.text).unwrap();
    let new = NewNote { entry: two.id, text: two.text.clone(), start_offset: 0, end_offset: 3, comment: "c".into() };
    pair.mac().add_note(new).unwrap();

    let manifest = published(&pair.mac);
    let data = manifest.folders[0].book_data_hash.clone().unwrap();
    for (hash, is_damaged) in [(sha256_hex(&[1, 2, 3, 4, 5]), false), (two.source_hash.clone(), true), (data, true)] {
        let mut shared = Shared::new(&pair.mac);
        if is_damaged {
            shared.damaged.insert(hash.clone())
        } else {
            shared.late.insert(hash.clone())
        };
        let needs = pair.phone().merge(&manifest, &shared).unwrap().needs;
        assert!(needs.contains(&Need { is_audio: false, hash }));
        for table in ["folders", "books", "entries", "texts", "notes", "tombstones"] {
            assert_eq!(pair.phone.count(table), 0, "{table}");
        }
        assert!(pair.phone.file_names().is_empty());
    }

    pair.settle();
    let phone = &pair.phone;
    assert_eq!(phone.manifest().unwrap(), pair.mac.manifest().unwrap());
    let shown = phone.folder(book).unwrap();
    assert!(shown.is_imported_book && shown.cover.is_some());
    assert_eq!(shown.reading_place, Some(ReadingPlace { entry: two.id, offset: 5 }));
    assert_eq!(phone.notes_of(two.id)[0].range, Some((0, 3)));
    let (mine, theirs) = (phone.book(book).unwrap(), pair.mac.book(book).unwrap());
    assert_eq!((mine.rows, mine.chapters), (theirs.rows, theirs.chapters));
    let images = phone.open_book(book, OpeningPlace::Saved).unwrap().images;
    assert_eq!(std::fs::read(images.values().next().unwrap()).unwrap(), [1, 2, 3, 4, 5]);

    // Nothing of it is asked for again.
    let shared = Shared::new(&pair.mac);
    pair.phone().merge(&manifest, &shared).unwrap();
    assert!(shared.asked.borrow().is_empty());
}

#[test]
fn a_book_whose_contents_name_a_missing_chapter_is_not_taken() {
    let pair = Pair::new();
    pair.mac().import(None).unwrap();
    let mut manifest = published(&pair.mac);
    let first = manifest.entries.iter().position(|entry| entry.title == "One").unwrap();
    manifest.entries.remove(first);
    pair.phone().merge(&manifest, &Shared::new(&pair.mac)).unwrap();
    assert!(pair.phone.folders().unwrap().is_empty() && pair.phone.count("entries") == 0);
}

#[test]
fn a_chapter_without_its_timings_comes_with_the_book_and_asks_again() {
    let pair = Pair::new();
    let book = pair.mac().import(None).unwrap().folder;
    let chapter = pair.mac.entries(book).unwrap().remove(0);
    let audio =
        NewAudio { file: pair.mac.staged("speech"), origin: generated(), text: chapter.text, words: timings(1.0) };
    pair.mac().install_audio(chapter.id, audio).unwrap();
    let manifest = published(&pair.mac);
    let mut shared = Shared::new(&pair.mac);
    let hash = pair.mac.entry_record(chapter.id).audio.unwrap().timings_hash.clone();
    shared.missing.insert(hash.clone());
    let needs = pair.phone().merge(&manifest, &shared).unwrap().needs;
    assert_eq!(needs, [Need { is_audio: false, hash }].into());
    assert_eq!(pair.phone.entries(book).unwrap().len(), 3);
    assert_eq!(pair.phone.entry(chapter.id).unwrap().audio, AudioState::None);
    pair.settle();
    assert_eq!(heard(&pair.phone, chapter.id).as_deref(), Some("speech"));
    assert_eq!(pair.phone.entry_record(chapter.id).version, 1);
}

#[test]
fn a_chapter_keeps_its_document() {
    let pair = Pair::new();
    let book = pair.mac().import(None).unwrap().folder;
    pair.settle();
    let chapter = pair.phone.entries(book).unwrap().remove(0);
    let mut manifest = published(&pair.mac);
    let theirs = manifest.entries.iter_mut().find(|entry| entry.id == chapter.id).unwrap();
    (theirs.source_hash, theirs.title, theirs.version) = (sha("other"), "Renamed".into(), 4);
    assert!(pair.phone().merge(&manifest, &Shared::new(&pair.mac)).unwrap().needs.is_empty());
    let mine = pair.phone.entry(chapter.id).unwrap();
    assert_eq!((mine.source_hash, mine.title.as_str()), (chapter.source_hash, "Renamed"));
}

/// One that was lost here is the only thing that is fetched of its book.
#[test]
fn a_lost_chapter_comes_back_alone() {
    let pair = Pair::new();
    let book = pair.mac().import(None).unwrap().folder;
    pair.settle();
    let chapter = pair.phone.entries(book).unwrap().remove(0);
    pair.phone.change(|change| Ok(change.execute("DELETE FROM entries WHERE id = ?", [chapter.id])?)).unwrap();
    let shared = Shared::new(&pair.mac);
    pair.phone().merge(&published(&pair.mac), &shared).unwrap();
    assert_eq!(*shared.asked.borrow(), std::slice::from_ref(&chapter.source_hash));
    assert_eq!(pair.phone.entries(book).unwrap()[0], chapter);
}

#[test]
fn a_deleted_book_goes_with_its_files_and_a_newer_one_comes_back_whole() {
    let pair = Pair::new();
    let book = pair.mac().import(None).unwrap().folder;
    pair.settle();
    let members = pair.phone.folder(book).unwrap().members;
    pair.phone().delete_folder(book, members).unwrap();
    pair.to_mac();
    assert!(pair.mac.folders().unwrap().is_empty() && pair.mac.file_names().is_empty());
    pair.settle();
    assert!(pair.phone.folders().unwrap().is_empty());
    assert_eq!((pair.mac.count("tombstones"), pair.phone.count("tombstones")), (4, 4));

    // Changed more often than deleted. Its chapters are not, and come back with it.
    let other = pair.mac().import(None).unwrap().folder;
    pair.settle();
    pair.phone().delete_folder(other, pair.phone.folder(other).unwrap().members).unwrap();
    for name in ["Once", "Twice"] {
        pair.mac().set_properties(other, properties(name));
    }
    pair.settle();
    for device in [&pair.mac, &pair.phone] {
        assert_eq!(device.names(None), ["Twice"]);
        assert_eq!((device.entries(other).unwrap().len(), device.count("tombstones")), (3, 4));
    }
}

/// The deletion waits for no screen, and all of a merge is told at once.
#[test]
fn a_merge_is_one_change_or_none() {
    let pair = Pair::new();
    let entry = pair.entry();
    let folder = pair.mac.entry(entry).unwrap().folder;
    install(pair.mac(), entry, "speech", generated());
    let added = pair.mac().new_folder("Added", None);
    pair.mac().set_cover(added, Some(b"cover")).unwrap();
    pair.mac().import(None).unwrap();
    pair.mac().delete_folder(folder, pair.mac.folder(folder).unwrap().members).unwrap();

    let before = pair.phone.manifest().unwrap();
    let recorder = recorder(&pair.phone);
    pair.phone.refuse_to_store(true);
    assert!(pair.phone().merge(&published(&pair.mac), &Shared::new(&pair.mac)).is_err());
    pair.phone.refuse_to_store(false);
    assert_eq!(pair.phone.manifest().unwrap(), before);
    assert!(pair.phone.file_names().is_empty() && recorder.0.lock().unwrap().is_empty());

    pair.to_phone();
    let told = recorder.0.lock().unwrap();
    assert!(told.len() == 1 && told[0].folders.len() == 3 && told[0].entries.contains(&entry));
    assert!(told[0].are_merged);
    drop(told);
    pair.phone.new_folder("The user's", None);
    assert!(!recorder.0.lock().unwrap()[1].are_merged);
}

/// The comment and the place are taken each from where it is right: the quote is there twice, and only the edit says which.
#[test]
fn a_newer_comment_does_not_bring_the_place_of_an_older_text() {
    for edits_first in [true, false] {
        let pair = Pair::new();
        let entry = pair.mac().new_entry(pair.mac.new_folder("Mine", None), "one one");
        let text = pair.mac.entry(entry).unwrap().text;
        let new = NewNote { entry, text, start_offset: 4, end_offset: 7, comment: "c".into() };
        let note = pair.mac().add_note(new).unwrap();
        pair.to_phone();
        pair.mac().edit_now(entry, None, Some("new one one"), false).unwrap();
        pair.phone().set_comment(note, TextChange { from: "c".into(), to: "later".into() }).unwrap();
        if edits_first {
            pair.to_phone()
        } else {
            pair.to_mac()
        }
        pair.settle();
        for device in [&pair.mac, &pair.phone] {
            let note = device.notes_of(entry).remove(0);
            assert_eq!((note.range, note.comment.as_str()), (Some((8, 11)), "later"));
        }
    }
}

/// The app finds the objects, and may use the library while it does.
#[test]
fn objects_are_looked_for_with_no_lock_held() {
    struct Writing<'a>(Shared<'a>, &'a Library);
    impl Objects for Writing<'_> {
        fn find(&self, hash: &str) -> Object {
            assert!(self.1.writer.try_lock().is_ok(), "the library is locked");
            self.1.new_folder("Meanwhile", None);
            self.0.find(hash)
        }
    }
    let pair = Pair::new();
    let entry = pair.mac().new_entry(pair.mac.new_folder("Mine", None), "one two three");
    install(pair.mac(), entry, "speech", generated());
    pair.mac().import(None).unwrap();
    let objects = Writing(Shared::new(&pair.mac), &pair.phone);
    assert!(pair.phone().merge(&published(&pair.mac), &objects).unwrap().needs.is_empty());
    assert_eq!(heard(&pair.phone, entry).as_deref(), Some("speech"));
    assert_eq!(pair.phone.count("entries"), 4);
}

#[test]
fn of_two_covers_of_one_moment_both_devices_take_the_same() {
    let pair = Pair::new();
    let folder = pair.mac().new_folder("Mine", None);
    pair.settle();
    pair.tick();
    pair.mac.set_cover(folder, Some(b"of the mac")).unwrap();
    pair.phone.set_cover(folder, Some(b"of the phone")).unwrap();
    // The winner stays the same while its file is on its way.
    for (from, to) in [(&pair.mac, &pair.phone), (&pair.phone, &pair.mac)] {
        let mut shared = Shared::new(from);
        shared.late.extend(["of the mac", "of the phone"].map(sha));
        to.merge(&published(from), &shared).unwrap();
    }
    pair.settle();
    let cover = |device: &Library| std::fs::read(device.folder(folder).unwrap().cover.unwrap()).unwrap();
    assert_eq!(cover(&pair.mac), cover(&pair.phone));
}

#[test]
fn of_two_audios_or_timings_of_one_moment_both_devices_take_the_same() {
    for names in [["of the mac", "of the phone"], ["same", "same"]] {
        let pair = Pair::new();
        let entry = pair.entry();
        pair.tick();
        for (device, name, pace) in [(&pair.mac, names[0], 1.0), (&pair.phone, names[1], 2.0)] {
            let text = device.entry(entry).unwrap().text;
            let audio = NewAudio { file: device.staged(name), origin: generated(), text, words: timings(pace) };
            device.install_audio(entry, audio).unwrap();
        }
        pair.settle();
        assert_eq!(heard(&pair.mac, entry), heard(&pair.phone, entry));
        assert_eq!(pair.mac.entry_record(entry).audio, pair.phone.entry_record(entry).audio);
        let words = |device: &Library| device.read(|store| entry_words(store, entry)).unwrap();
        assert_eq!(words(&pair.mac), words(&pair.phone));
        assert_eq!(words(&pair.mac).len(), 3);
    }
}

fn entry_words(store: &rusqlite::Connection, id: Uuid) -> Result<Vec<TimedWord>> {
    entry(store, id)?.words(store)
}

/// Their timings are stored as they came: read and written anew, a number could be another one, and their hash too.
#[test]
fn an_entry_goes_on_to_a_third_device_with_its_timings() {
    let pair = Pair::new();
    let entry = pair.entry();
    let third = library();
    for name in ["new", "replaced"] {
        let text = pair.mac.entry(entry).unwrap().text;
        // Valid JSON that this version would not write so.
        let json = b"[[0, 3, 0.00009070294784580499, 1.50]]";
        let audio =
            NewAudio { file: pair.mac.staged(name), origin: generated(), text, words: vec![word(0, 3, 0.0, 1.5)] };
        pair.mac().install_audio(entry, audio).unwrap();
        pair.mac.change(|c| pair.mac.entry_record(entry).store_words(c, json)).unwrap();
        pair.mac.change_record(entry, |entry: &mut EntryRecord| {
            entry.audio.as_mut().unwrap().timings_hash = sha256_hex(json);
        });
        pair.to_phone();
        assert!(sync(&pair.phone, &third).is_empty());
        assert_eq!(heard(&third, entry).as_deref(), Some(name));
    }
}

/// Also by a device whose text is the later one. Otherwise each would refuse the other's copy from then on.
#[test]
fn a_recording_that_was_replaced_elsewhere_goes_though_the_text_here_is_newer() {
    for to_mac_first in [true, false] {
        let pair = Pair::new();
        let entry = pair.entry();
        install(pair.mac(), entry, "first", recording());
        pair.settle();
        install(pair.mac(), entry, "second", recording());
        for text in ["one two", "one"] {
            pair.phone().edit_now(entry, None, Some(text), false).unwrap();
        }
        if to_mac_first {
            pair.to_mac()
        } else {
            pair.to_phone()
        }
        pair.settle();
        for device in [&pair.mac, &pair.phone] {
            assert_eq!(heard(device, entry).as_deref(), Some("second"));
            assert_eq!(device.markdown(entry).unwrap(), "one");
        }
    }
}

#[test]
fn deletions_of_one_version_are_the_same_on_both_devices() {
    let pair = Pair::new();
    let entry = pair.entry();
    pair.mac().delete_entry(entry).unwrap();
    pair.phone().delete_entry(entry).unwrap();
    pair.settle();
    assert_eq!(pair.mac.tombstone(entry), pair.phone.tombstone(entry));

    // Recordings deleted before are told of too, though neither record is the later one.
    let entry = pair.entry();
    pair.mac.change_record(entry, |entry: &mut EntryRecord| entry.deleted_recordings.0 = vec!["b".into(), "a".into()]);
    pair.phone.change_record(entry, |entry: &mut EntryRecord| entry.deleted_recordings.0 = vec!["b".into(); 2]);
    pair.settle();
    for device in [&pair.mac, &pair.phone] {
        assert_eq!(device.entry_record(entry).deleted_recordings.0, ["a", "b", "b"]);
    }
}

/// Each made its text in its own way, and the quote is there twice.
#[test]
fn of_two_exact_places_of_a_note_both_devices_take_the_same() {
    let pair = Pair::new();
    let entry = pair.mac().new_entry(pair.mac.new_folder("Mine", None), "red blue");
    let text = pair.mac.entry(entry).unwrap().text;
    let new = NewNote { entry, text, start_offset: 0, end_offset: 3, comment: "c".into() };
    pair.mac().add_note(new).unwrap();
    pair.to_phone();
    pair.mac().edit_now(entry, None, Some("red blue red"), false).unwrap();
    pair.phone().edit_now(entry, None, Some("blue red"), false).unwrap();
    pair.phone().edit_now(entry, None, Some("red blue red"), false).unwrap();
    assert_ne!(pair.mac.notes_of(entry)[0].range, pair.phone.notes_of(entry)[0].range);
    pair.settle();
    assert_eq!(pair.mac.notes_of(entry), pair.phone.notes_of(entry));
}

/// A device that has no audio of the entry knows of the deletion, and gets a later text from one that does not.
#[test]
fn a_deleted_recording_does_not_come_back_with_a_newer_text() {
    let pair = Pair::new();
    let entry = pair.entry();
    install(pair.mac(), entry, "recording", recording());
    pair.settle();
    pair.phone().edit_now(entry, None, Some("one two"), false).unwrap();
    install(pair.mac(), entry, "speech", generated());
    // The Mac hears of the text before the phone hears of the deletion.
    pair.to_mac();
    pair.settle();
    for device in [&pair.mac, &pair.phone] {
        assert_eq!(device.entry(entry).unwrap().audio, AudioState::None);
        assert_eq!(device.markdown(entry).unwrap(), "one two");
    }
}

/// The version of a record is kept for its deletions. It says nothing of audio made for the text that came.
#[test]
fn audio_made_for_a_new_text_is_not_lost_to_a_device_that_had_more_versions() {
    let pair = Pair::new();
    let entry = pair.entry();
    for name in ["one", "two", "three"] {
        install(pair.mac(), entry, name, generated());
    }
    pair.phone().edit_now(entry, None, Some("one two three four"), false).unwrap();
    pair.to_mac();
    for name in ["new", "newer"] {
        install(pair.phone(), entry, name, generated());
        pair.to_phone();
        assert_eq!(heard(&pair.phone, entry).as_deref(), Some(name));
    }
    pair.settle();
    assert_eq!(heard(&pair.mac, entry).as_deref(), Some("newer"));
}

/// As on a full disk: everything but the audio is taken, and what could not be copied is asked for again.
#[test]
fn audio_that_cannot_be_copied_holds_back_nothing_else() {
    let pair = Pair::new();
    let entry = pair.mac().new_entry(pair.mac.new_folder("Mine", None), "one two three");
    install(pair.mac(), entry, "speech", generated());
    let (audio, aside) = (pair.phone.files.audio.clone(), pair.phone.root.path().join("aside"));
    std::fs::rename(&audio, &aside).unwrap();
    let merged = pair.phone().merge(&published(&pair.mac), &Shared::new(&pair.mac)).unwrap();
    assert_eq!(merged.needs, audio_need("speech"));
    assert_eq!(pair.phone.markdown(entry).unwrap(), "one two three");
    std::fs::rename(&aside, &audio).unwrap();
    pair.settle();
    assert_eq!(heard(&pair.phone, entry).as_deref(), Some("speech"));
}

/// The records are stored before the audio comes, and the library can be used while it is copied.
#[test]
fn audio_comes_after_the_records_in_changes_of_its_own() {
    let pair = Pair::new();
    let folder = pair.mac().new_folder("Mine", None);
    let entries: Vec<_> = (0..20).map(|_| pair.mac.new_entry(folder, "one two three")).collect();
    for &entry in &entries {
        install(&pair.mac, entry, "speech", generated());
    }
    let recorder = recorder(&pair.phone);
    pair.to_phone();
    let told = recorder.0.lock().unwrap();
    assert!(told.len() > 2 && told[0].folders.contains(&folder) && told[0].entries.len() == 20);
    assert!(told[1..].iter().all(|changes| changes.folders.is_empty() && changes.entries.len() < 20));
    assert!(entries.iter().all(|&entry| heard(&pair.phone, entry).as_deref() == Some("speech")));
    assert_eq!(pair.phone.file_names().len(), 20);
}

#[test]
fn a_note_made_before_an_edit_here_moves_with_it() {
    for is_known in [true, false] {
        for to_mac_first in [true, false] {
            let pair = Pair::new();
            let entry = pair.mac().new_entry(pair.mac.new_folder("Mine", None), "x one, one! one.");
            pair.to_phone();
            let text = pair.phone.entry(entry).unwrap().text;
            let new = NewNote { entry, text, start_offset: 7, end_offset: 10, comment: "c".into() };
            pair.phone().add_note(new).unwrap();
            pair.mac().edit_now(entry, None, Some("y one! one."), false).unwrap();
            if !is_known {
                // As after the next launch.
                pair.mac.recent().edits.clear();
            }
            if to_mac_first {
                pair.to_mac();
                let range = pair.mac.notes_of(entry)[0].range;
                assert!(range.is_none() || range == Some((2, 5)), "{range:?} is a guess");
            }
            pair.settle();
            for device in [&pair.mac, &pair.phone] {
                assert_eq!(device.notes_of(entry)[0].range, Some((2, 5)));
            }
        }
    }
}

/// The edit here and the one that comes are both known.
#[test]
fn a_note_moves_over_two_edits() {
    let pair = Pair::new();
    let entry = pair.mac().new_entry(pair.mac.new_folder("Mine", None), "one one");
    pair.to_phone();
    let text = pair.phone.entry(entry).unwrap().text;
    let new = NewNote { entry, text, start_offset: 4, end_offset: 7, comment: "c".into() };
    pair.phone().add_note(new).unwrap();
    let mut manifest = published(&pair.phone);
    pair.mac().edit_now(entry, None, Some("a one one"), false).unwrap();
    pair.phone().edit_now(entry, None, Some("b"), false).unwrap();
    pair.phone().edit_now(entry, None, Some("a one one one"), false).unwrap();
    // The note as it was before those edits.
    let notes = std::mem::take(&mut manifest.notes);
    manifest = published(&pair.phone);
    manifest.notes = notes;
    pair.mac().merge(&manifest, &Shared::new(&pair.phone)).unwrap();
    assert_eq!(pair.mac.notes_of(entry)[0].range, Some((6, 9)));
}

/// The text cannot come without costing the recording. Everything else does, and the app can say so.
#[test]
fn an_entry_that_a_recording_blocks_is_told_of_and_gets_its_notes() {
    let pair = Pair::new();
    let entry = pair.entry();
    install(pair.mac(), entry, "recording", recording());
    pair.phone().edit_now(entry, None, Some("zzzz yyyyy"), false).unwrap();
    let text = pair.phone.entry(entry).unwrap().text;
    pair.phone().add_note(NewNote { entry, text, start_offset: 0, end_offset: 4, comment: "c".into() }).unwrap();
    let merged = pair.mac().merge(&published(&pair.phone), &Shared::new(&pair.phone)).unwrap();
    assert_eq!((merged.needs.len(), merged.blocked), (0, [entry].into()));
    let note = pair.mac.notes_of(entry).remove(0);
    assert_eq!((note.quote.as_str(), note.comment.as_str(), note.range), ("zzzz", "c", None));
    assert_eq!(pair.mac.markdown(entry).unwrap(), "one two three");
    let recorder = recorder(&pair.mac);
    sync(&pair.phone, &pair.mac);
    assert!(recorder.0.lock().unwrap().is_empty());
}

/// Its text is neither the one before the edit that is remembered nor the one after.
#[test]
fn an_edit_of_a_deleted_entry_says_nothing_of_the_one_that_comes_back() {
    let pair = Pair::new();
    let entry = pair.mac().new_entry(pair.mac.new_folder("Mine", None), "one one");
    pair.to_phone();
    let text = pair.phone.entry(entry).unwrap().text;
    let new = NewNote { entry, text: text.clone(), start_offset: 0, end_offset: 3, comment: "c".into() };
    pair.phone().add_note(new).unwrap();
    let notes = pair.phone.manifest().unwrap().notes;
    pair.mac().edit_now(entry, None, Some("one one x"), false).unwrap();
    pair.mac().delete_entry(entry).unwrap();
    for body in ["none", "one two one"] {
        pair.phone().edit_now(entry, None, Some(body), false).unwrap();
    }
    pair.phone().raise_version(entry);
    let manifest = Manifest { notes, ..published(&pair.phone) };
    pair.mac().merge(&manifest, &Shared::new(&pair.phone)).unwrap();
    assert_eq!(pair.mac.markdown(entry).unwrap(), "one two one");
    assert_eq!(pair.mac.notes_of(entry)[0].range, None);
    // Nor of an open reader's place.
    assert_eq!(pair.mac.current_offset(entry, 5, &text), None);
}

#[test]
fn audio_removed_on_one_device_goes_from_the_other_and_does_not_come_back() {
    for origin in [generated(), recording()] {
        let pair = Pair::new();
        let entry = pair.entry();
        install(pair.mac(), entry, "old", origin);
        pair.settle();
        assert_eq!(heard(&pair.phone, entry).as_deref(), Some("old"));
        assert_eq!(pair.phone().remove_all_audio(&[entry]), 1);
        pair.settle();
        for device in [&pair.mac, &pair.phone] {
            assert!(device.entry(entry).unwrap().audio == AudioState::None && device.file_names().is_empty());
        }
        // What is made later is new audio for both.
        install(pair.mac(), entry, "new", generated());
        pair.settle();
        assert_eq!(heard(&pair.phone, entry).as_deref(), Some("new"));
    }
}

/// Though the seconds in the audio before are the later ones.
#[test]
fn seconds_in_replaced_audio_do_not_hide_those_in_the_new() {
    let pair = Pair::new();
    let entry = pair.entry();
    install(pair.mac(), entry, "old", generated());
    pair.settle();
    install(pair.mac(), entry, "new", generated());
    pair.mac().listen(entry, 0.4, None).unwrap();
    pair.phone().save_listened(entry, &sha("old"), 1.4, None).unwrap();
    pair.settle();
    assert_eq!(pair.mac.manifest().unwrap().entries, pair.phone.manifest().unwrap().entries);
}

#[test]
fn a_book_whose_links_name_a_missing_chapter_is_not_taken() {
    let pair = Pair::new();
    pair.mac().import(None).unwrap();
    let mut manifest = published(&pair.mac);
    // The one that is not in the contents.
    manifest.entries.retain(|entry| entry.is_primary);
    pair.phone().merge(&manifest, &Shared::new(&pair.mac)).unwrap();
    assert!(pair.phone.folders().unwrap().is_empty());
}

impl Library {
    fn raise_version(&self, entry: Uuid) {
        self.change_record(entry, |entry: &mut EntryRecord| entry.version += 5);
    }
}
