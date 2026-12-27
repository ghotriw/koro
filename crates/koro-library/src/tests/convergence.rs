//! Three devices that change the same library apart, then sync in every order. `SyncConvergenceTests` of koro-swift.

use std::cell::Cell;
use std::collections::HashSet;

use super::merge::{Shared, published, sync};
use super::*;
use crate::hierarchy::Hierarchy;
use crate::time::Dated;

const ORDERS: [[usize; 3]; 6] = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]];

// The same on every device. A ring opens at the least ID.
const INNER: Uuid = Uuid::from_u128(1);
const DEEP: Uuid = Uuid::from_u128(2);
const BESIDE: Uuid = Uuid::from_u128(3);
const FOLDER: Uuid = Uuid::from_u128(4);
const ONE: Uuid = Uuid::from_u128(11);
const TWO: Uuid = Uuid::from_u128(12);
const INNER_ENTRY: Uuid = Uuid::from_u128(13);
const DEEP_ENTRY: Uuid = Uuid::from_u128(14);
const ADDED: Uuid = Uuid::from_u128(15);
const NOTE: Uuid = Uuid::from_u128(21);

const MADE: Time = Time(1_000);

struct Devices {
    all: Vec<Fixture>,
    now: Cell<i64>,
}

impl std::ops::Index<usize> for Devices {
    type Output = Fixture;
    /// The device, at a later time than any before.
    fn index(&self, index: usize) -> &Fixture {
        self.now.set(self.now.get() + 1_000);
        self.all.iter().for_each(|device| device.set_time(self.now.get()));
        &self.all[index]
    }
}

impl Fixture {
    fn put_folder(&self, id: Uuid, name: &str, parent: Option<Uuid>) {
        let mut folder = FolderRecord::new(id, name.into(), "star".into(), FolderKind::Collection, 0, MADE);
        folder.parent_id = parent;
        self.change(|change| folder.save(change)).unwrap();
    }

    fn put_entry(&self, id: Uuid, folder: Uuid, title: &str, body: &str, position: i64) {
        let mut entry = EntryRecord::new(id, folder, title.into(), ContentKind::Markdown, position, MADE);
        let text = crate::audio::project(ContentKind::Markdown, body.as_bytes()).unwrap();
        self.change(|change| entry.set_source(change, body.as_bytes(), &text)).unwrap();
    }

    fn has(&self, id: Uuid) -> bool {
        self.entry(id).is_ok()
    }

    /// Changes that raise the version and nothing else.
    fn raise_entry(&self, id: Uuid, times: usize) {
        let now = self.clock.now();
        self.change_record(id, |entry: &mut EntryRecord| (0..times).for_each(|_| entry.mark_updated(now)));
    }

    fn raise_folder(&self, id: Uuid, times: usize) {
        let now = self.clock.now();
        self.change_record(id, |folder: &mut FolderRecord| (0..times).for_each(|_| folder.mark_updated(now)));
    }

    fn delete(&self, folder: Uuid) {
        self.delete_folder(folder, self.folder(folder).unwrap().members).unwrap();
    }

    fn comment(&self, comment: &str) {
        let from = self.notes_of(ONE)[0].comment.clone();
        self.set_comment(NOTE, TextChange { from, to: comment.into() }).unwrap();
    }

    /// What must be the same everywhere.
    fn state(&self) -> Vec<String> {
        let folders = self.read(|store| FolderRecord::all(store)).unwrap();
        let tree = Hierarchy::new(&folders);
        let name = |id: Uuid| folders.iter().find(|folder| folder.id == id).map_or("-", |folder| folder.name.as_str());
        let label = |id: Uuid| match id {
            INNER => "Inner".to_owned(),
            DEEP => "Deep".into(),
            BESIDE => "Beside".into(),
            FOLDER => "Folder".into(),
            ONE => "one".into(),
            TWO => "two".into(),
            INNER_ENTRY => "inner entry".into(),
            DEEP_ENTRY => "deep entry".into(),
            ADDED => "added".into(),
            NOTE => "note".into(),
            other => other.to_string(),
        };
        let mut state: Vec<_> = folders
            .iter()
            .map(|f| format!("folder {} in {} v{}", f.name, tree.parent(f.id).map_or("-", name), f.version))
            .collect();
        for entry in self.read(|store| EntryRecord::all(store)).unwrap() {
            let body = self.markdown(entry.id).unwrap_or_else(|_| entry.source_hash.clone());
            let (title, folder, version) = (&entry.title, name(entry.folder_id), entry.version);
            state.push(format!("entry {} {title} [{body}] in {folder} v{version}", label(entry.id)));
        }
        for note in self.read(|store| NoteRecord::all(store)).unwrap() {
            let range = note.range.map(|range| range.location);
            state.push(format!("note {} [{}] at {range:?} v{}", note.quote, note.comment, note.version));
        }
        for tombstone in self.read(|store| Tombstone::all(store)).unwrap() {
            let with: Vec<_> = tombstone.with_folders.iter().map(|with| (label(with.folder), with.version)).collect();
            state.push(format!("tombstone {} {:?} with {with:?}", label(tombstone.id), tombstone.version));
        }
        state.sort();
        state
    }
}

/// "Folder" with two entries, the first of which has a note; and with `is_nested` "Folder" ⊃ "Inner" ⊃ "Deep", each of the
/// two with an entry, and "Beside" at the top. The same on every device.
fn devices(is_nested: bool) -> Devices {
    let all: Vec<_> = (0..3).map(|_| library()).collect();
    for device in &all {
        device.put_folder(FOLDER, "Folder", None);
        device.put_entry(ONE, FOLDER, "One", "alpha beta gamma", 0);
        device.put_entry(TWO, FOLDER, "Two", "alpha beta gamma", 1);
        let note = NoteRecord {
            id: NOTE,
            entry_id: ONE,
            quote: "beta".into(),
            comment: String::new(),
            range: Some(store::Json(Span { location: 6, length: 4 })),
            text: store::Json(device.entry(ONE).unwrap().text),
            created_at: MADE,
            updated_at: MADE,
            version: 0,
        };
        device.change(|change| note.save(change)).unwrap();
        if is_nested {
            device.put_folder(INNER, "Inner", Some(FOLDER));
            device.put_folder(DEEP, "Deep", Some(INNER));
            device.put_folder(BESIDE, "Beside", None);
            device.put_entry(INNER_ENTRY, INNER, "Inner entry", "inner", 0);
            device.put_entry(DEEP_ENTRY, DEEP, "Deep entry", "deep", 0);
        }
    }
    Devices { all, now: Cell::new(MADE.0) }
}

/// Every field that the device tells the others, record by record.
fn whole(device: &Library) -> Vec<String> {
    let manifest = device.manifest().unwrap();
    let mut records: Vec<_> = manifest.folders.iter().map(|record| format!("{record:?}")).collect();
    records.extend(manifest.entries.iter().map(|record| format!("{record:?}")));
    records.extend(manifest.notes.iter().map(|record| format!("{record:?}")));
    records.extend(manifest.tombstones.iter().map(|record| format!("{record:?}")));
    records.sort();
    records
}

/// Syncs the devices in `order` until nothing should change, and returns the one state.
#[track_caller]
fn converge(devices: &Devices, order: [usize; 3]) -> Vec<String> {
    // What the user did last may be noted only.
    devices.all.iter().for_each(|device| device.store().unwrap());
    for _ in 0..3 {
        for reader in order {
            for writer in order.into_iter().filter(|&writer| writer != reader) {
                assert!(sync(&devices[writer], &devices[reader]).is_empty());
            }
        }
    }
    let states: Vec<_> = devices.all.iter().map(|device| device.state()).collect();
    assert!(states[0] == states[1] && states[1] == states[2], "order {order:?}: {states:#?}");
    // And everything else they say of it.
    let all: Vec<_> = devices.all.iter().map(|device| whole(device)).collect();
    assert_eq!(all[0], all[1], "order {order:?}");
    assert_eq!(all[1], all[2], "order {order:?}");
    states.into_iter().next().unwrap()
}

/// The state after `change`, which must not depend on the order.
#[track_caller]
fn outcome(is_nested: bool, change: impl Fn(&Devices)) -> State {
    let mut states = ORDERS.map(|order| {
        let devices = devices(is_nested);
        change(&devices);
        (order, converge(&devices, order))
    });
    for (order, state) in &states[1..] {
        assert_eq!(*state, states[0].1, "order {order:?}");
    }
    State(std::mem::take(&mut states[0].1))
}

struct State(Vec<String>);

impl State {
    fn has(&self, start: &str) -> bool {
        self.0.iter().any(|line| line.starts_with(start))
    }

    fn count(&self, start: &str) -> usize {
        self.0.iter().filter(|line| line.starts_with(start)).count()
    }

    fn living(&self) -> Vec<&str> {
        self.0.iter().map(String::as_str).filter(|line| !line.starts_with("tombstone")).collect()
    }
}

#[test]
fn a_deletion_wins_over_an_edit_of_the_same_version() {
    let state = outcome(false, |devices| {
        devices[0].edit_now(ONE, Some("Edited"), None, false).unwrap();
        devices[1].delete_entry(ONE).unwrap();
    });
    assert_eq!(state.living().len(), 2);
    assert!(state.has("tombstone one") && state.has("entry two"));
}

#[test]
fn an_edit_of_a_higher_version_brings_a_deleted_entry_back() {
    let state = outcome(false, |devices| {
        devices[0].edit_now(ONE, Some("Edited"), None, false).unwrap();
        devices[0].edit_now(ONE, Some("Edited twice"), None, false).unwrap();
        devices[1].delete_entry(ONE).unwrap();
    });
    assert!(state.has("entry one Edited twice [alpha beta gamma] in Folder"));
    // Its notes come back with it.
    assert!(state.has("note beta") && !state.has("tombstone"));
}

#[test]
fn three_edits_of_one_version_end_in_one() {
    let state = outcome(false, |devices| {
        for index in 0..3 {
            let device = &devices[index];
            device.edit_now(ONE, Some(&format!("Title {index}")), Some(&format!("body {index}")), false).unwrap();
            device.set_properties(FOLDER, properties(&format!("Name {index}")));
            device.comment(&format!("Comment {index}"));
            // The same moment on all three: only the contents tell them apart.
            device.change_record(ONE, |entry: &mut EntryRecord| {
                (entry.version, entry.updated_at, entry.text_updated_at) = (5, MADE, None);
            });
            device.change_record(FOLDER, |folder: &mut FolderRecord| (folder.version, folder.updated_at) = (5, MADE));
            device.change_record(NOTE, |note: &mut NoteRecord| (note.version, note.updated_at) = (5, MADE));
        }
    });
    assert!(state.has("entry one Title 2 [body 2] in Name 2") && state.has("note beta [Comment 2]"));
}

#[test]
fn a_comment_is_not_lost_to_the_note_moving_with_new_text() {
    let state = outcome(false, |devices| {
        devices[0].edit_now(ONE, None, Some("new words, then alpha beta gamma"), false).unwrap();
        devices[1].comment("Written elsewhere");
    });
    assert!(state.has("note beta [Written elsewhere] at Some(22) v1"));
}

#[test]
fn what_is_in_a_deleted_folder_goes_with_it_also_when_others_changed_it() {
    let state = outcome(false, |devices| {
        devices[0].delete(FOLDER);
        devices[1].raise_entry(ONE, 3);
        devices[1].put_entry(ADDED, FOLDER, "New", "new", 2);
    });
    assert!(state.living().is_empty() && state.has("tombstone added"));
}

#[test]
fn a_folder_is_deleted_elsewhere_with_the_folders_inside() {
    let state = outcome(true, |devices| devices[0].delete(FOLDER));
    assert_eq!(state.living(), ["folder Beside in - v0"]);
}

#[test]
fn a_folder_moved_out_of_one_deleted_elsewhere_stays_with_its_entries() {
    let state = outcome(true, |devices| {
        devices[0].delete(FOLDER);
        devices[1].move_folder(DEEP, Some(BESIDE)).unwrap();
    });
    assert_eq!(
        state.living(),
        ["entry deep entry Deep entry [deep] in Deep v0", "folder Beside in - v0", "folder Deep in Beside v0"]
    );
    assert!(!state.has("tombstone deep entry") && state.has("tombstone inner entry"));
}

#[test]
fn a_folder_renamed_inside_one_deleted_elsewhere_is_at_the_top_with_its_entries() {
    let state = outcome(true, |devices| {
        devices[2].delete(FOLDER);
        devices[0].set_properties(INNER, properties("Renamed"));
    });
    assert!(state.has("folder Renamed in - v1") && state.has("entry inner entry Inner entry [inner] in Renamed v0"));
    assert!(state.has("folder Deep in Renamed v0") && state.has("entry deep entry Deep entry [deep] in Deep v0"));
}

#[test]
fn a_folder_added_inside_one_deleted_elsewhere_is_at_the_top() {
    let state = outcome(true, |devices| {
        devices[0].delete(FOLDER);
        devices[1].put_folder(ADDED, "New", Some(DEEP));
    });
    assert!(state.has("folder New in - v0"));
}

#[test]
fn an_entry_deleted_by_itself_stays_deleted_when_its_folder_comes_back() {
    let state = outcome(true, |devices| {
        devices[0].delete_entry(DEEP_ENTRY).unwrap();
        devices[0].delete(FOLDER);
        devices[1].move_folder(DEEP, None).unwrap();
    });
    assert!(state.has("folder Deep in - v0") && state.has("tombstone deep entry Some(1) with []"));
}

#[test]
fn a_folder_that_stays_keeps_the_folders_inside() {
    let state = outcome(true, |devices| {
        devices[0].delete(FOLDER);
        devices[1].move_folder(INNER, Some(BESIDE)).unwrap();
    });
    assert!(state.has("folder Inner in Beside v0") && state.has("folder Deep in Inner v0"));
    assert!(state.has("entry deep entry Deep entry [deep] in Deep v0") && !state.has("folder Folder"));
}

#[test]
fn a_folder_that_outranks_its_deletion_keeps_everything_inside() {
    let state = outcome(true, |devices| {
        devices[0].delete(FOLDER);
        devices[1].raise_folder(FOLDER, 2);
    });
    assert_eq!((state.count("folder"), state.count("entry"), state.count("tombstone")), (4, 4, 0));
}

/// Deleted by itself on one device and with its folder, in a higher version, on another; a third keeps the folder.
#[test]
fn an_entrys_own_deletion_outlives_the_one_with_its_folder() {
    let state = outcome(false, |devices| {
        devices[0].raise_entry(ONE, 1);
        devices[0].delete(FOLDER);
        devices[1].delete_entry(ONE).unwrap();
        devices[2].raise_folder(FOLDER, 2);
    });
    assert!(state.has("folder Folder") && state.has("entry two") && !state.has("entry one"));
}

#[test]
fn an_entry_moved_out_of_a_folder_deleted_elsewhere_stays_with_its_notes() {
    let state = outcome(true, |devices| {
        devices[0].delete(FOLDER);
        devices[1].move_entry(ONE, BESIDE).unwrap();
    });
    assert!(state.has("entry one One [alpha beta gamma] in Beside v0") && state.has("note beta"));
    assert!(!state.has("entry two") && !state.has("tombstone one"));
}

/// The device that deleted the folder saw the entry elsewhere: nobody deleted the entry.
#[test]
fn an_entry_moved_into_a_folder_deleted_elsewhere_goes_back() {
    let state = outcome(true, |devices| {
        devices[0].delete(BESIDE);
        devices[1].move_entry(ONE, BESIDE).unwrap();
    });
    assert!(state.has("entry one One [alpha beta gamma] in Folder") && !state.has("folder Beside"));
}

/// Whatever else the deleting device changed in it first.
#[test]
fn a_move_outlives_a_deletion_after_many_changes() {
    let state = outcome(true, |devices| {
        devices[0].raise_entry(ONE, 3);
        devices[0].raise_folder(INNER, 3);
        devices[0].delete(FOLDER);
        devices[1].move_entry(ONE, BESIDE).unwrap();
        devices[1].move_folder(INNER, None).unwrap();
    });
    assert!(state.has("entry one One [alpha beta gamma] in Beside") && state.has("folder Inner in -"));
    assert!(state.has("folder Deep in Inner") && !state.has("folder Folder") && !state.has("entry two"));
}

/// Each device deleted the folder where the other has the entry: nobody deleted the entry.
#[test]
fn an_entry_whose_folders_are_both_deleted_keeps_the_one_it_was_moved_to() {
    for order in ORDERS {
        let devices = devices(true);
        devices[0].delete(BESIDE);
        devices[1].move_entry(DEEP_ENTRY, BESIDE).unwrap();
        devices[1].delete(DEEP);
        let state = State(converge(&devices, order));
        // Later than its deletion, on every device.
        assert!(state.has("folder Beside in - v2") && !state.has("folder Deep") && !state.has("tombstone Beside"));
        assert!(state.has("entry deep entry Deep entry [deep] in Beside"));
    }
}

/// Whichever came later: they change different things.
#[test]
fn a_move_and_an_edit_on_two_devices_both_stay() {
    for moves_last in [true, false] {
        let state = outcome(true, |devices| {
            for moves in [!moves_last, moves_last] {
                if moves {
                    devices[1].move_entry(ONE, BESIDE).unwrap();
                    devices[1].move_folder(DEEP, None).unwrap();
                } else {
                    devices[0].edit_now(ONE, Some("New"), Some("new text"), false).unwrap();
                    devices[0].set_properties(DEEP, properties("Renamed"));
                }
            }
        });
        assert!(state.has("entry one New [new text] in Beside") && state.has("folder Renamed in -"));
    }
}

#[test]
fn ordering_a_folder_keeps_a_text_edited_elsewhere() {
    for after_a_move in [true, false] {
        let state = outcome(true, |devices| {
            devices[0].edit_now(ONE, Some("New"), Some("new text"), false).unwrap();
            let folder = if after_a_move { INNER } else { FOLDER };
            if after_a_move {
                devices[1].move_entry(ONE, INNER).unwrap();
            }
            let mut entries: Vec<_> = devices[1].entries(folder).unwrap().iter().map(|entry| entry.id).collect();
            entries.reverse();
            devices[1].order_entries(folder, &entries).unwrap();
        });
        let folder = if after_a_move { "Inner" } else { "Folder" };
        assert!(state.has(&format!("entry one New [new text] in {folder}")));
    }
}

#[test]
fn of_two_orders_the_later_holds_whole() {
    for order in ORDERS {
        let devices = devices(false);
        devices[0].order_entries(FOLDER, &[ONE, TWO]).unwrap();
        devices[1].order_entries(FOLDER, &[TWO, ONE]).unwrap();
        // A higher version says nothing of the order.
        devices[0].raise_entry(ONE, 3);
        converge(&devices, order);
        for device in &devices.all {
            let found: Vec<_> = device.entries(FOLDER).unwrap().iter().map(|entry| entry.id).collect();
            assert_eq!(found, [TWO, ONE]);
        }
    }
}

/// A clock that ran ahead once leaves a date that both devices go on from, and then both changes have the same one.
#[test]
fn of_two_changes_of_one_date_all_devices_take_the_same() {
    let later = Some(Time(1_000_000_000));
    for order in ORDERS {
        let devices = devices(true);
        for device in &devices.all {
            device.put_entry(ADDED, FOLDER, "Three", "three", 2);
            for id in [ONE, TWO, ADDED] {
                let order = SortOrder { position: 0, at: later, id: Some(FOLDER) };
                device.change_record(id, |entry: &mut EntryRecord| entry.sort_order.0 = order);
            }
            device.change_record(INNER_ENTRY, |entry: &mut EntryRecord| entry.moved_at = later);
            device.change_record(FOLDER, |folder: &mut FolderRecord| {
                folder.last_entry.0 = Dated { value: None, at: later };
            });
        }
        let orders = [[ADDED, ONE, TWO], [TWO, ONE, ADDED]];
        for (index, entries) in orders.iter().enumerate() {
            devices[index].order_entries(FOLDER, entries).unwrap();
            devices[index].set_last_entry(entries[0]).unwrap();
        }
        // Into the same folder, which holds one entry more on one of them.
        devices[0].move_entry(DEEP_ENTRY, BESIDE).unwrap();
        for index in 0..2 {
            devices[index].move_entry(INNER_ENTRY, BESIDE).unwrap();
        }
        converge(&devices, order);
        let last: HashSet<_> = devices.all.iter().map(|d| d.folder_record(FOLDER).last_entry.value).collect();
        assert_eq!(last.len(), 1);
        for device in &devices.all {
            let found: Vec<_> = device.entries(FOLDER).unwrap().iter().map(|entry| entry.id).collect();
            // One of the two, not a mix.
            assert!(orders.iter().any(|order| found == order));
        }
    }
}

/// Only the third device still has what both deleted. Its copy comes back with the folder, unless it syncs first and
/// takes the deletions.
#[test]
fn an_entry_that_two_devices_deleted_with_folders_that_stay() {
    let came_back = ORDERS.map(|order| {
        let devices = devices(true);
        devices[0].delete(FOLDER);
        devices[0].raise_folder(BESIDE, 2);
        devices[1].raise_folder(INNER, 2);
        devices[1].move_entry(INNER_ENTRY, BESIDE).unwrap();
        devices[1].delete(BESIDE);
        let state = State(converge(&devices, order));
        assert!(state.has("folder Inner in -") && state.has("folder Beside in -"));
        // Where it was, on every device or on none.
        let entries: Vec<_> = state.0.iter().filter(|line| line.starts_with("entry inner entry")).collect();
        assert!(entries.iter().all(|line| line.contains(" in Inner ")));
        !entries.is_empty()
    });
    assert_eq!(came_back, ORDERS.map(|order| order[0] != 2));
}

/// The entry came back once, over its deletion, which a device that is away still tells of.
#[test]
fn a_newer_text_of_a_lower_version_does_not_bring_an_old_deletion_back() {
    let devices = devices(false);
    let (mac, phone, away) = (0, 1, 2);
    devices[away].raise_entry(ONE, 2);
    devices[away].delete_entry(ONE).unwrap();
    devices[mac].raise_entry(ONE, 4);
    devices[phone].edit_now(ONE, None, Some("new text"), false).unwrap();
    for (from, to) in [(phone, mac), (away, mac), (mac, phone), (away, phone)] {
        sync(&devices[from], &devices[to]);
    }
    for device in [mac, phone] {
        assert_eq!(devices[device].markdown(ONE).unwrap(), "new text");
    }
}

/// The device that made the edit may never sync again.
#[test]
fn an_edit_is_taken_though_the_entry_was_moved_into_a_deleted_folder() {
    let devices = devices(true);
    devices[0].delete(BESIDE);
    devices[1].edit_now(ONE, Some("New"), Some("new text"), false).unwrap();
    devices[1].move_entry(ONE, BESIDE).unwrap();
    sync(&devices[1], &devices[0]);
    let taken = devices[0].entry(ONE).unwrap();
    assert_eq!((taken.title.as_str(), taken.folder), ("New", FOLDER));
    assert_eq!(devices[0].markdown(ONE).unwrap(), "new text");
}

#[test]
fn moves_of_one_moment_end_in_one_place() {
    let state = outcome(true, |devices| {
        for (index, folder) in [INNER, BESIDE].into_iter().enumerate() {
            devices[index].move_entry(ONE, folder).unwrap();
            devices[index].change_record(ONE, |entry: &mut EntryRecord| entry.moved_at = Some(MADE));
        }
        for (index, parent) in [Some(BESIDE), Some(FOLDER), None].into_iter().enumerate() {
            devices[index].move_folder(DEEP, parent).unwrap();
            devices[index].change_record(DEEP, |folder: &mut FolderRecord| folder.moved_at = Some(MADE));
        }
    });
    assert_eq!((state.count("entry one"), state.count("folder Deep")), (1, 1));
}

#[test]
fn folders_moved_into_each_other_make_one_tree_on_every_device() {
    let state = outcome(true, |devices| {
        devices[0].move_folder(INNER, Some(BESIDE)).unwrap();
        devices[1].move_folder(BESIDE, Some(DEEP)).unwrap();
    });
    // The ring opens at Inner, which has the least ID.
    for folder in ["folder Inner in - v0", "folder Deep in Inner v0", "folder Beside in Deep v0"] {
        assert!(state.has(folder), "{folder}");
    }
}

#[test]
fn a_deleted_note_and_a_deleted_folder_stay_deleted() {
    let state = outcome(false, |devices| {
        devices[0].comment("Kept?");
        devices[1].delete_note(NOTE).unwrap();
        devices[2].delete(FOLDER);
    });
    assert!(state.living().is_empty());
    let state = outcome(false, |devices| {
        devices[0].comment("Lost");
        devices[1].delete_note(NOTE).unwrap();
        devices[2].edit_now(ONE, None, Some("so alpha beta gamma"), false).unwrap();
    });
    assert!(!state.has("note") && state.has("tombstone note"));
}

/// A book in a folder that was moved out of one deleted elsewhere stays whole.
#[test]
fn a_book_stays_with_the_folder_it_is_in() {
    for order in ORDERS {
        let devices = devices(true);
        let book = devices[0].import(Some(DEEP)).unwrap().folder;
        converge(&devices, order);
        devices[0].delete(FOLDER);
        devices[1].move_folder(DEEP, None).unwrap();
        for _ in 0..3 {
            for reader in order {
                for writer in order.into_iter().filter(|&writer| writer != reader) {
                    sync(&devices[writer], &devices[reader]);
                }
            }
        }
        for device in &devices.all {
            assert_eq!(device.folder(book).unwrap().parent, Some(DEEP));
            assert_eq!((device.entries(book).unwrap().len(), device.count("folders")), (3, 3));
            assert!(device.open_book(book, OpeningPlace::Saved).is_ok());
        }
    }
}

pub struct Random(pub u64);

impl Random {
    pub fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let value = (self.0 ^ (self.0 >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        let value = (value ^ (value >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        value ^ (value >> 31)
    }

    pub fn below(&mut self, end: usize) -> usize {
        (self.next() % end as u64) as usize
    }
}

/// Moves, deletes or edits something; the same for the same numbers. Returns what it did.
fn change_anything(device: &Fixture, random: &mut Random) -> String {
    let mut folders = device.read(|store| FolderRecord::all(store)).unwrap();
    let mut entries = device.read(|store| EntryRecord::all(store)).unwrap();
    folders.sort_by_key(|folder| folder.id);
    entries.sort_by_key(|entry| entry.id);
    let kind = random.below(10);
    if folders.is_empty() {
        return "nothing".into();
    }
    let (folder, target) = (&folders[random.below(folders.len())], &folders[random.below(folders.len())]);
    let entry = (!entries.is_empty()).then(|| &entries[random.below(entries.len())]);
    match (kind, entry) {
        (0..=1, _) => match device.move_folder(folder.id, Some(target.id)) {
            Ok(()) => format!("move {} into {}", folder.name, target.name),
            Err(_) => "nothing".into(),
        },
        (2..=4, _) => {
            device.delete(folder.id);
            format!("delete {}", folder.name)
        }
        (5..=7, Some(entry)) => {
            device.move_entry(entry.id, folder.id).unwrap();
            // And orders the folder.
            let mut ids: Vec<_> = device.entries(folder.id).unwrap().iter().map(|entry| entry.id).collect();
            ids.sort_by_key(|_| random.next());
            device.order_entries(folder.id, &ids).unwrap();
            format!("move {} into {}", entry.title, folder.name)
        }
        (8, Some(entry)) => {
            device.delete_entry(entry.id).unwrap();
            format!("delete {}", entry.title)
        }
        _ => {
            if let Some(entry) = entry {
                device.raise_entry(entry.id, 2);
            }
            device.raise_folder(folder.id, 2);
            format!("edit {} and {}", entry.map_or("-", |entry| &entry.title), folder.name)
        }
    }
}

/// Two devices change anything apart, and a third passes it on: all end in the same library, and an entry that nobody
/// deleted is in it. Whoever syncs first it is the same one, except for an entry that one of them deleted with a folder that
/// stays: the copy of the third device can bring it back, as in `an_entry_that_two_devices_deleted_with_folders_that_stay`.
#[test]
fn any_changes_on_two_devices_end_the_same_and_lose_nothing() {
    // Another start tries other changes.
    let start = std::env::var("KORO_SEED").map_or(0, |seed| seed.parse().unwrap());
    for seed in start..start + 8 {
        let mut states: Vec<Vec<String>> = vec![];
        for order in ORDERS {
            let devices = devices(true);
            let mut random = Random(seed);
            let mut done = vec![];
            for index in 0..2 {
                for _ in 0..3 {
                    done.push(format!("{index}: {}", change_anything(&devices[index], &mut random)));
                }
            }
            let kept = [ONE, TWO, INNER_ENTRY, DEEP_ENTRY].into_iter().filter(|&id| devices[0].has(id));
            let kept: Vec<_> = kept.filter(|&id| devices[1].has(id)).collect();
            let mut state = converge(&devices, order);
            for &id in &kept {
                assert!(devices[0].has(id), "seed {seed}: {id} is lost, {done:?}: {state:#?}");
            }
            let names = [(ONE, "one"), (TWO, "two"), (INNER_ENTRY, "inner entry"), (DEEP_ENTRY, "deep entry")];
            for (_, name) in names.iter().filter(|(id, _)| !kept.contains(id)) {
                state.retain(|line| {
                    let is_of_it =
                        ["entry", "tombstone"].iter().any(|kind| line.starts_with(&format!("{kind} {name} ")));
                    !is_of_it && !(*name == "one" && line.starts_with("note"))
                });
            }
            if let Some(first) = states.first() {
                assert_eq!(*first, state, "seed {seed}, order {order:?}: {done:?}");
            }
            states.push(state);
        }
    }
}

/// What holds in every library, whatever was merged into it.
fn assert_sound(device: &Fixture, when: &str) {
    let mut files = vec![];
    for entry in device.read(|store| EntryRecord::all(store)).unwrap() {
        let source = device.read(|store| entry.source(store));
        let text = crate::audio::project(entry.kind, &source.unwrap()).unwrap();
        assert_eq!((&text.identity(), text.length()), (&entry.text.0, entry.text_length), "{when}");
        for place in entry.place.iter() {
            assert!(place.text == *entry.text && place.offset <= entry.text_length, "{when}: {place:?}");
        }
        let words = device.read(|store| entry.stored_words(store)).unwrap();
        let Some(audio) = &entry.audio else {
            assert!(entry.audio_file.is_none() && words.is_empty() && !entry.audio_is_freed, "{when}: {entry:?}");
            continue;
        };
        assert!(audio.text == *entry.text && !words.is_empty(), "{when}: {entry:?}");
        let json: Vec<u8> = device
            .read(|store| Ok(store::value(store, "SELECT words FROM timings WHERE entry_id = ?", entry.id)?.unwrap()))
            .unwrap();
        assert_eq!(sha256_hex(&json), audio.timings_hash, "{when}");
        assert!(!(entry.has_recording() && entry.audio_is_freed), "{when}: only speech is freed");
        if let Some(file) = &entry.audio_file {
            let bytes = std::fs::read(device.files.audio.join(file)).unwrap();
            assert!(sha256_hex(&bytes) == audio.hash && !entry.audio_is_freed, "{when}");
            files.push(file.clone());
        }
    }
    for note in device.read(|store| NoteRecord::all(store)).unwrap() {
        let entry = device.entry_record(note.entry_id);
        let text = device.read(|store| entry.projection(store)).unwrap();
        if let Some(range) = &note.range {
            assert_eq!(*note.text, *entry.text, "{when}: {note:?}");
            assert_eq!(crate::notes::slice(text.text(), range.0), Some(note.quote.as_str()), "{when}: {note:?}");
        }
    }
    for folder in device.read(|store| FolderRecord::all(store)).unwrap() {
        if let Some(file) = &folder.cover_file {
            let bytes = std::fs::read(device.files.covers.join(file)).unwrap();
            assert_eq!(Some(sha256_hex(&bytes)), folder.cover_hash, "{when}");
            files.push(file.clone());
        }
    }
    for book in device.read(|store| BookRecord::all(store)).unwrap() {
        let chapters: HashSet<_> = device.entries(book.folder_id).unwrap().iter().map(|entry| entry.id).collect();
        assert!(book.data.source_refs.iter().all(|reference| chapters.contains(&reference.entry)), "{when}");
        for image in &book.data.resources {
            let bytes = std::fs::read(device.files.book(book.folder_id).join(&image.hash)).unwrap();
            assert_eq!(sha256_hex(&bytes), image.hash, "{when}");
            files.push(image.hash.clone());
        }
        files.extend(book.source_file.clone());
        if let Some(place) = &device.folder_record(book.folder_id).reading_place {
            assert!(chapters.contains(&place.entry), "{when}");
            assert_eq!(*device.entry_record(place.entry).text, place.place.text, "{when}");
        }
    }
    files.sort();
    let mut found = device.file_names();
    found.sort();
    assert_eq!(found, files, "{when}: a file that nothing names");
}

/// Changes one thing in the entry, in its folder, or in the book it is a chapter of, of all that is not a move.
fn change_a_field(device: &Fixture, id: Uuid, random: &mut Random, may_record: bool) -> String {
    let texts = ["so red", "so red blue", "so red blue red", "so blue red", "so red red red", "so none"];
    let Ok(entry) = device.entry(id) else { return "nothing".into() };
    let (text, folder, is_chapter) = (entry.text, entry.folder, entry.kind == ContentKind::Document);
    let kind = random.below(17);
    match kind {
        0..=2 if is_chapter => {
            let offset = random.below(9) as u32;
            device.note(&[Progress::Read { entry: id, offset, text }]).unwrap();
        }
        0..=2 => {
            let body = texts[random.below(texts.len())];
            device.edit_now(id, None, Some(body), false).unwrap();
            return format!("write {body}");
        }
        3..=4 => {
            let record = device.entry_record(id);
            let body = device.read(|store| record.projection(store)).unwrap().text().to_owned();
            let quote = if is_chapter { "e" } else { "red" };
            let places: Vec<_> = body.match_indices(quote).map(|(place, _)| place as u32).collect();
            if !places.is_empty() {
                let start_offset = places[random.below(places.len())];
                let end_offset = start_offset + quote.len() as u32;
                let new = NewNote { entry: id, text, start_offset, end_offset, comment: String::new() };
                device.add_note(new).unwrap();
            }
        }
        5 => {
            if let Some(note) = device.notes_of(id).first() {
                let to = format!("{}", random.below(3));
                device.set_comment(note.id, TextChange { from: note.comment.clone(), to }).unwrap();
            }
        }
        6..=7 => {
            let origin = if may_record && random.below(2) == 0 { recording() } else { generated() };
            let pace = 0.1 + random.below(1_000_000) as f64 / 7_919_993.0;
            let audio = device.staged(&format!("audio {} of {id}", random.below(4)));
            let words = vec![word(0, 2, 0.0, pace)];
            device.install_audio(id, NewAudio { file: audio, origin, text, words }).unwrap();
        }
        8 => {
            if entry.audio_hash.is_some() {
                device.listen(id, random.below(1_000_000) as f64 / 999_983.0, None).unwrap();
            }
        }
        9 => {
            let offset = random.below(9) as u32;
            device.note(&[Progress::Read { entry: id, offset, text }]).unwrap();
        }
        10 => {
            device.set_cover(folder, [None, Some(&b"a"[..]), Some(b"b")][random.below(3)]).unwrap();
            device.set_finished(id, random.below(2) == 0).unwrap();
        }
        11 => {
            // Refused for a recording, and for audio that is not here.
            let _ = device.free_audio(id);
        }
        12 if is_chapter => {
            // Seldom, or there would be nothing to change.
            if random.below(3) == 0 {
                device.delete(folder);
            }
        }
        12 => device.delete_entry(id).unwrap(),
        13 => {
            if let Some(note) = device.notes_of(id).first() {
                device.delete_note(note.id).unwrap();
            }
        }
        // As at the next launch.
        14 => device.recent().edits.clear(),
        15 => {
            device.raise_entry(id, 3);
            device.raise_folder(folder, random.below(3));
        }
        _ => {
            let speed = 0.5 + random.below(40) as f64 / 20.0;
            device.set_speech(folder, Speech { voice: "aoede".into(), speed }).unwrap();
        }
    }
    format!("change {kind}{}", if is_chapter { " of the book" } else { "" })
}

/// Everything about one entry that an audio, a text and a deletion of a recording can do to each other. The third device only
/// passes it on.
fn change_text_or_audio(device: &Fixture, random: &mut Random, may_record: bool) -> String {
    let (text, kind) = (device.entry(ONE).unwrap().text, random.below(5));
    match kind {
        0..=1 => {
            let body = ["so red", "so red blue", "so blue red", "so red blue red"][random.below(4)];
            device.edit_now(ONE, None, Some(body), false).unwrap();
            format!("write {body}")
        }
        2 => format!("free: {}", device.free_audio(ONE).is_ok()),
        _ => {
            let (name, is_recording) = (format!("audio {}", random.next()), may_record && random.below(2) == 0);
            let origin = if is_recording { recording() } else { generated() };
            let words = vec![word(0, 2, 0.0, 1.0)];
            device.install_audio(ONE, NewAudio { file: device.staged(&name), origin, text, words }).unwrap();
            format!("{name}, a recording: {is_recording}")
        }
    }
}

/// To agree is not enough: devices can agree on a loss. What the last text got on its own device, after it was written, is
/// there in the end, whatever the others did before they knew of it. And a recording goes only by the hand of its user.
#[test]
fn audio_made_for_the_last_text_is_kept() {
    let start = std::env::var("KORO_SEED").map_or(0, |seed| seed.parse().unwrap());
    for seed in start..start + 20 {
        let devices = devices(false);
        devices[0].edit_now(ONE, None, Some("so red blue red"), false).unwrap();
        for to in [1, 2] {
            sync(&devices[0], &devices[to]);
        }
        let (mut random, mut done) = (Random(seed), vec![]);
        for _ in 0..random.below(4) {
            for index in 0..2 {
                for _ in 0..random.below(4) {
                    let what = change_text_or_audio(&devices[index], &mut random, index == 0);
                    done.push(format!("{index}: {what}"));
                }
            }
            let (from, to) = (random.below(3), random.below(3));
            if from != to {
                sync(&devices[from], &devices[to]);
                done.push(format!("{from} to {to}"));
            }
        }
        // A text that is later than all others, by a device that need not know them.
        let writer = random.below(2);
        let last = devices.all.iter().map(|device| device.entry_record(ONE).text_version).max().unwrap();
        for index in 0..=(last - devices.all[writer].entry_record(ONE).text_version) {
            let body = if index % 2 == 0 { "so it ends" } else { "so it does" };
            devices[writer].edit_now(ONE, None, Some(body), false).unwrap();
        }
        done.push(format!("{writer}: the last text"));
        let mut made = None;
        for _ in 0..random.below(4) {
            let to = (writer + 1 + random.below(2)) % 3;
            match random.below(3) {
                // Told, but nothing comes back.
                0 => _ = sync(&devices[writer], &devices[to]),
                1 => _ = (sync(&devices[writer], &devices[to]), sync(&devices[to], &devices[writer])),
                _ => {
                    let (name, text) = (format!("last {}", random.next()), devices[writer].entry(ONE).unwrap().text);
                    let words = vec![word(0, 2, 0.0, 1.0)];
                    let audio = NewAudio { file: devices.all[writer].staged(&name), origin: generated(), text, words };
                    devices[writer].install_audio(ONE, audio).unwrap();
                    made = Some(name);
                }
            }
            done.push(format!("to {to}, {made:?}"));
        }
        let kept: Vec<_> = devices.all.iter().filter(|device| device.entry_record(ONE).has_recording()).collect();
        let mut kept: HashSet<_> = kept.iter().map(|device| device.entry(ONE).unwrap().audio_hash.unwrap()).collect();
        // Speech, which can be made again, gives way to a recording, also to one that proves to be deleted.
        let had_recording = !kept.is_empty();
        for device in &devices.all {
            // Known to be deleted somewhere, it goes, and does not come back.
            device.entry_record(ONE).deleted_recordings.iter().for_each(|hash| _ = kept.remove(hash));
        }
        for _ in 0..4 {
            for reader in ORDERS[random.below(6)] {
                for writer in (0..3).filter(|&writer| writer != reader) {
                    sync(&devices[writer], &devices[reader]);
                }
            }
        }
        for device in &devices.all {
            let when = format!("seed {seed}: {done:?}");
            assert_sound(device, &when);
            assert_eq!(whole(device), whole(&devices.all[0]), "{when}");
            assert!(device.markdown(ONE).unwrap().starts_with("so it"), "{when}");
            let entry = device.entry_record(ONE);
            let hash = entry.audio.as_ref().map(|audio| audio.hash.clone());
            let is_deleted = |hash: &String| entry.deleted_recordings.contains(hash);
            if entry.has_recording() {
                assert!(kept.contains(hash.as_ref().unwrap()), "{when}: a recording came back");
            } else {
                assert!(kept.iter().all(is_deleted), "{when}: a recording is lost");
                if let Some(made) = made.as_ref().filter(|_| !had_recording) {
                    assert_eq!(hash, Some(sha(made)), "{when}: the audio of the last text is lost");
                }
            }
        }
    }
}

/// Each device says the same of every field in the end, also when they changed it in one moment. Recordings are made on one
/// device only, since of two each device keeps its own, and of a word that every text has: a recording refuses a text that
/// has none of its words.
#[test]
fn any_changes_of_fields_end_the_same() {
    let start = std::env::var("KORO_SEED").map_or(0, |seed| seed.parse().unwrap());
    for seed in start..start + 10 {
        let devices = devices(false);
        for index in 0..3 {
            devices[index].change_record(ONE, |entry: &mut EntryRecord| entry.updated_at = MADE);
        }
        devices[0].edit_now(ONE, None, Some("so red blue red"), false).unwrap();
        let book = devices[0].import(None).unwrap().folder;
        let chapter = devices[0].entries(book).unwrap()[1].id;
        sync(&devices[0], &devices[1]);
        sync(&devices[0], &devices[2]);
        let mut random = Random(seed);
        // Of two recordings each device keeps its own, so then only what holds in every library is looked at.
        let all_record = random.below(4) == 0;
        let mut done = vec![];
        // They know of each other's changes, or do not, and change it again.
        for _ in 0..2 + random.below(5) {
            devices.now.set(devices.now.get() + 1_000);
            for index in 0..3 {
                for _ in 0..random.below(6) {
                    let id = if random.below(3) == 0 { chapter } else { ONE };
                    // Without an index the clocks stand still.
                    let device = if random.below(2) == 0 { &devices.all[index] } else { &devices[index] };
                    done.push(format!(
                        "{index}: {}",
                        change_a_field(device, id, &mut random, all_record || index == 0)
                    ));
                }
            }
            let (from, to) = (random.below(3), random.below(3));
            if from != to {
                // Some objects are on their way, or damaged. What is taken is whole all the same.
                let manifest = published(&devices[from]);
                let mut shared = Shared::new(&devices.all[from]);
                shared.unreliable = Some(random.next());
                devices[to].merge(&manifest, &shared).unwrap();
                done.push(format!("{from} to {to}"));
            }
            for device in &devices.all {
                assert_sound(device, &format!("seed {seed}: {done:?}"));
            }
        }
        let order = ORDERS[random.below(6)];
        println!("seed {seed}: {done:?}");
        let mut needs = Default::default();
        for _ in 0..4 {
            needs = std::collections::BTreeSet::new();
            for reader in order {
                for writer in order.into_iter().filter(|&writer| writer != reader) {
                    needs.extend(sync(&devices[writer], &devices[reader]));
                }
            }
        }
        // Freed by all, or replaced before another device had it.
        let has = |need: &Need| devices.all.iter().any(|d| matches!(Shared::new(d).find(&need.hash), Object::Here(_)));
        assert!(!needs.iter().any(has), "seed {seed}: {needs:?}");
        for device in &devices.all {
            assert_sound(device, &format!("seed {seed}: {done:?}"));
        }
        if all_record {
            continue;
        }
        let all: Vec<_> = devices.all.iter().map(|device| whole(device)).collect();
        for other in &all[1..] {
            let left: Vec<_> = all[0].iter().filter(|line| !other.contains(line)).collect();
            let right: Vec<_> = other.iter().filter(|line| !all[0].contains(line)).collect();
            assert!(left.is_empty() && right.is_empty(), "seed {seed}: {left:#?} and {right:#?}");
        }
    }
}
