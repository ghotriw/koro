use super::*;
use crate::hierarchy::Hierarchy;

/// a ⊃ b ⊃ c, and d beside a. Their IDs are in the order of their names, and a was used last.
struct Tree {
    library: Fixture,
    a: Uuid,
    b: Uuid,
    c: Uuid,
    d: Uuid,
}

fn tree() -> Tree {
    let library = library();
    let [a, b, c, d] = [1, 2, 3, 4].map(Uuid::from_u128);
    library
        .change(|change| {
            for (id, name, parent) in [(a, "a", None), (b, "b", Some(a)), (c, "c", Some(b)), (d, "d", None)] {
                let number = id.as_u128() as i64;
                let (name, icon) = (name.into(), "star".into());
                let mut record = FolderRecord::new(id, name, icon, FolderKind::Collection, number, Time(100 - number));
                record.parent_id = parent;
                record.save(change)?;
            }
            Ok(())
        })
        .unwrap();
    Tree { library, a, b, c, d }
}

impl Tree {
    fn set(&self, id: Uuid, work: impl FnOnce(&mut FolderRecord)) {
        self.library.change_record(id, work);
    }

    fn contents(&self, id: Uuid) -> Contents {
        self.library.folder(id).unwrap().contents
    }

    fn delete(&self, id: Uuid) {
        self.library.delete_folder(id, self.members(id)).unwrap();
    }

    fn members(&self, id: Uuid) -> u64 {
        self.library.folder(id).unwrap().members
    }

    fn parent(&self, id: Uuid) -> Option<Uuid> {
        self.library.folder(id).unwrap().parent
    }
}

#[test]
fn folders_are_found_inside_each_other() {
    let tree = tree();
    assert_eq!(tree.library.names(None), ["a", "d"]);
    assert_eq!(tree.library.names(Some(tree.a)), ["b"]);
    assert_eq!(tree.parent(tree.c), Some(tree.b));
    let all: Vec<_> = tree.library.folders().unwrap().into_iter().map(|folder| folder.id).collect();
    assert_eq!(all, [tree.a, tree.d, tree.b, tree.c]);
}

#[test]
fn a_folder_without_a_usable_parent_is_at_the_top() {
    let tree = tree();
    tree.set(tree.b, |b| b.parent_id = Some(Uuid::new_v4()));
    tree.set(tree.d, |d| d.kind = FolderKind::Book);
    tree.set(tree.c, |c| c.parent_id = Some(tree.d));
    assert_eq!(tree.library.names(None), ["a", "b", "c", "d"]);
}

#[test]
fn a_ring_opens_at_its_least_folder_whatever_the_order() {
    let tree = tree();
    tree.set(tree.a, |a| a.parent_id = Some(tree.c));
    tree.set(tree.d, |d| d.parent_id = Some(tree.c));
    let records = tree.library.read(FolderRecord::all).unwrap();
    for order in [[0, 1, 2, 3], [3, 2, 1, 0], [2, 0, 3, 1]] {
        let records = order.map(|index: usize| records[index].clone());
        assert_eq!(Hierarchy::new(&records).all(), [tree.a, tree.b, tree.c, tree.d]);
    }
    tree.set(tree.d, |d| d.parent_id = Some(tree.d));
    assert_eq!(tree.library.names(None), ["a", "d"]);
}

#[test]
fn what_is_used_deep_inside_brings_its_folders_first() {
    let tree = tree();
    tree.set(tree.d, |d| d.note_activity(Time(200)));
    assert_eq!(tree.library.names(None), ["d", "a"]);
    tree.set(tree.c, |c| c.note_activity(Time(300)));
    assert_eq!(tree.library.names(None), ["a", "d"]);
    assert_eq!(tree.library.folder(tree.a).unwrap().last_activity_at, Time(300));
    // Worked out, not stored.
    assert_eq!(tree.library.folder_record(tree.a).last_activity_at, Time(99));
    tree.set(tree.c, |c| c.note_activity(Time(250)));
    assert_eq!(tree.library.folder_record(tree.c).last_activity_at, Time(300));
}

#[test]
fn folders_of_one_date_keep_their_order() {
    let tree = tree();
    for (id, position) in [(tree.a, 2), (tree.d, 1)] {
        tree.set(id, |folder| {
            folder.last_activity_at = Time(500);
            folder.sort_position = position;
        });
    }
    assert_eq!(tree.library.names(None), ["d", "a"]);
}

#[test]
fn what_is_inside_is_counted_at_any_depth() {
    let tree = tree();
    for folder in [tree.a, tree.c, tree.d] {
        tree.library.new_entry(folder, "text");
    }
    tree.set(tree.d, |d| (d.kind, d.parent_id) = (FolderKind::Book, Some(tree.c)));
    assert_eq!(tree.contents(tree.a), Contents { folders: 2, books: 1, entries: 2 });
    assert_eq!(tree.contents(tree.d), Contents::default());
    assert_eq!(tree.library.folder(tree.d).unwrap().item_count, 1);
    assert_eq!(tree.library.folder(tree.a).unwrap().item_count, 2);
}

#[test]
fn a_deep_tree_is_read() {
    let mut records = vec![];
    for index in 0..5000 {
        let id = Uuid::new_v4();
        let mut record = FolderRecord::new(id, String::new(), String::new(), FolderKind::Collection, index, Time(0));
        record.parent_id = records.last().map(|last: &FolderRecord| last.id);
        records.push(record);
    }
    let tree = Hierarchy::new(&records);
    assert_eq!((tree.children(None).len(), tree.subtree(records[0].id).len()), (1, 5000));
}

// Moving.

#[test]
fn a_folder_moves_with_what_is_in_it() {
    let Tree { library, a, b, c, d } = tree();
    library.move_folder(b, Some(d)).unwrap();
    assert_eq!(library.names(Some(d)), ["b"]);
    assert!(library.names(Some(b)) == ["c"] && library.names(Some(a)).is_empty());
    let moved = library.folder_record(b);
    assert!(moved.moved_at.is_some() && moved.version == 0 && library.folder_record(c).moved_at.is_none());
    library.move_folder(b, None).unwrap();
    let again = library.folder_record(b);
    assert!(again.moved_at > moved.moved_at && again.parent_id.is_none());
    // Where it is already.
    library.move_folder(b, None).unwrap();
    assert_eq!(library.folder_record(b), again);
}

#[test]
fn a_folder_does_not_go_into_itself_nor_into_a_book() {
    let tree = tree();
    tree.set(tree.d, |d| d.kind = FolderKind::Book);
    for (folder, parent) in [(tree.a, tree.a), (tree.a, tree.c), (tree.a, tree.d)] {
        assert!(matches!(tree.library.move_folder(folder, Some(parent)), Err(Error::MoveNotPossible)));
    }
    let made = tree.library.add_folder(properties("New"), None, Some(tree.d));
    assert!(matches!(made, Err(Error::MoveNotPossible)));
    tree.library.move_folder(tree.d, Some(tree.c)).unwrap();
}

#[test]
fn a_move_in_a_ring_moves_no_other() {
    let Tree { library, a, b, c, .. } = tree();
    // It opens at a: a ⊃ b ⊃ c, where a names c.
    library.change_record(a, |a: &mut FolderRecord| a.parent_id = Some(c));
    library.move_folder(c, None).unwrap();
    assert!(library.names(None).len() == 3 && library.names(Some(a)) == ["b"]);
    assert!(library.names(Some(b)).is_empty());

    // Moving c beside b makes a new ring, a ⊃ c.
    let Tree { library, a, b, c, .. } = tree();
    library.change_record(a, |a: &mut FolderRecord| a.parent_id = Some(c));
    library.move_folder(c, Some(a)).unwrap();
    assert_eq!(library.names(None), ["a", "d"]);
    assert!(library.names(Some(a)).len() == 2 && library.names(Some(b)).is_empty());
}

#[test]
fn a_folder_is_made_inside_another_that_is_still_there() {
    let tree = tree();
    let new = tree.library.new_folder("New", Some(tree.c));
    assert_eq!(tree.parent(new), Some(tree.c));
    tree.delete(tree.d);
    let made = tree.library.add_folder(properties("New"), None, Some(tree.d));
    assert!(matches!(made, Err(Error::FolderDeleted)));
}

#[test]
fn an_entry_moves_to_the_end_of_another_folder() {
    let tree = tree();
    let library = &tree.library;
    let (entry, other) = (library.new_entry(tree.a, "text"), library.new_entry(tree.b, "other"));
    library.change_record(other, |other: &mut EntryRecord| other.sort_order.position = 4);

    library.move_entry(entry, tree.b).unwrap();
    let ids = |folder| library.entries(folder).unwrap().into_iter().map(|entry| entry.id).collect::<Vec<_>>();
    assert!(ids(tree.a).is_empty() && ids(tree.b) == [other, entry]);
    let moved = library.entry_record(entry);
    assert!(moved.moved_at.is_some() && moved.sort_order.position == 5 && moved.version == 0);
    // Where it is already.
    library.move_entry(entry, tree.b).unwrap();
    assert_eq!(library.entry_record(entry), moved);

    // Its former folder goes without it.
    library.move_entry(entry, tree.d).unwrap();
    tree.delete(tree.b);
    assert_eq!(library.count("entries"), 1);
    assert!(matches!(library.move_entry(entry, tree.b), Err(Error::FolderDeleted)));
    assert!(matches!(library.move_entry(other, tree.d), Err(Error::EntryDeleted)));
}

#[test]
fn an_entry_does_not_go_into_a_book_nor_a_chapter_out_of_one() {
    let library = library();
    let folder = library.new_folder("Mine", None);
    let entry = library.new_entry(folder, "text");
    let book = library.import(None).unwrap().folder;
    let chapter = library.entries(book).unwrap()[0].id;
    for (entry, folder) in [(entry, book), (chapter, folder)] {
        assert!(matches!(library.move_entry(entry, folder), Err(Error::MoveNotPossible)));
    }
    assert!(matches!(library.add_entry(book, "New".into(), "text"), Err(Error::MoveNotPossible)));
    assert!(matches!(library.order_entries(book, &[]), Err(Error::MoveNotPossible)));
    assert!(matches!(library.delete_entry(chapter), Err(Error::ReadOnly)));
    assert!(matches!(library.edit_now(chapter, None, Some("text"), false), Err(Error::ReadOnly)));
}

#[test]
fn entries_are_ordered_whole_and_by_date_and_id_where_that_is_equal() {
    let library = library();
    let folder = library.new_folder("Mine", None);
    let [one, two, three] = ["1", "2", "3"].map(|body| library.new_entry(folder, body));
    let ids = || library.entries(folder).unwrap().into_iter().map(|entry| entry.id).collect::<Vec<_>>();
    assert_eq!(ids(), [one, two, three]);

    // One that came meanwhile follows as it was.
    library.order_entries(folder, &[three, one]).unwrap();
    assert_eq!(ids(), [three, one, two]);
    let orders = [one, two, three].map(|id| library.entry_record(id).sort_order.0);
    assert!(orders.iter().all(|order| order.at.is_some() && (order.at, order.id) == (orders[0].at, orders[0].id)));
    library.order_entries(folder, &[one, two, three]).unwrap();
    assert!(library.entry_record(one).sort_order.at > orders[0].at && library.entry_record(one).version == 0);

    for (id, created) in [(one, 20), (two, 10), (three, 20)] {
        library.change_record(id, |entry: &mut EntryRecord| {
            entry.sort_order.position = 0;
            entry.created_at = Time(created);
        });
    }
    assert_eq!(ids(), [two, one.min(three), one.max(three)]);
}

// Dates.

#[test]
fn a_choice_that_changes_nothing_keeps_its_date_and_another_beats_a_later_one() {
    let library = library();
    let id = library.new_folder("Mine", None);
    assert_eq!(library.folder_record(id).continuous_playback.at, None);
    let off = FolderProperties { continuous_playback: false, ..properties("Mine") };
    let future = Time(Time::now().0 + 1_000_000);
    library.change_record(id, |folder: &mut FolderRecord| folder.continuous_playback.at = Some(future));

    library.set_properties(id, properties("Mine"));
    assert_eq!(library.folder_record(id).continuous_playback.at, Some(future));
    library.set_properties(id, off.clone());
    let playback = library.folder_record(id).continuous_playback.0;
    assert!(!playback.value && playback.at > Some(future));

    let new = library.add_folder(off, None, None).unwrap();
    assert!(library.folder_record(new).continuous_playback.at.is_some());
}

#[test]
fn adding_an_entry_is_activity_and_renaming_is_not() {
    let library = library();
    let id = library.new_folder("Mine", None);
    library.change_record(id, |folder: &mut FolderRecord| folder.last_activity_at = Time(20));
    library.set_properties(id, properties("New"));
    assert_eq!(library.folder_record(id).last_activity_at, Time(20));
    assert_eq!((library.folder_record(id).version, library.folder(id).unwrap().name.as_str()), (1, "New"));
    library.new_entry(id, "text");
    assert!(library.folder_record(id).last_activity_at > Time(20));
}

#[test]
fn a_change_goes_beyond_every_version_known() {
    let library = library();
    let id = library.new_folder("Mine", None);
    library.change_record(id, |folder: &mut FolderRecord| (folder.version, folder.observed_version) = (3, 7));
    library.set_properties(id, properties("New"));
    assert_eq!(library.folder_record(id).version, 8);
    // Deleted elsewhere in a later version: a move keeps it.
    library.change_record(id, |folder: &mut FolderRecord| folder.observed_version = 9);
    let other = library.new_folder("Other", None);
    library.move_folder(id, Some(other)).unwrap();
    assert_eq!(library.folder_record(id).version, 10);
}

#[test]
fn an_entry_is_finished_and_unfinished_with_a_later_date() {
    let library = library();
    let entry = library.new_entry(library.new_folder("Mine", None), "text");
    library.set_finished(entry, true).unwrap();
    let first = library.entry_record(entry).finished.0;
    assert!(library.entry(entry).unwrap().finished_at.is_some());
    library.set_finished(entry, false).unwrap();
    let second = library.entry_record(entry).finished.0;
    assert!(second.value.is_none() && second.at > first.at);
}

/// Two windows with one folder.
#[test]
fn only_the_properties_the_user_changed_are_set() {
    let library = library();
    let id = library.new_folder("Mine", None);
    let from = properties("Mine");
    library.change_folder(id, from.clone(), properties("New"), None).unwrap();
    let icon = FolderProperties { icon: "globe".into(), ..from.clone() };
    library.change_folder(id, from.clone(), icon, None).unwrap();
    let folder = library.folder(id).unwrap();
    assert_eq!((folder.name.as_str(), folder.icon.as_str()), ("New", "globe"));

    // The cover goes with them, or nothing does.
    let change = || library.change_folder(id, from.clone(), properties("Newer"), Some(CoverChange::Set(b"new".into())));
    library.refuse_to_store(true);
    assert!(change().is_err());
    library.refuse_to_store(false);
    let folder = library.folder(id).unwrap();
    assert!(folder.name == "New" && folder.cover.is_none() && library.file_names().is_empty());
    change().unwrap();
    let folder = library.folder(id).unwrap();
    assert_eq!((folder.name.as_str(), std::fs::read(folder.cover.unwrap()).unwrap()), ("Newer", b"new".to_vec()));
}

/// A version that nothing raised loses to a real change made on another device, and to a deletion there.
#[test]
fn a_change_of_a_folder_that_changes_nothing_is_none() {
    let library = library();
    let id = library.new_folder("Mine", None);
    let from = properties("Mine");
    library.set_cover(id, Some(b"cover")).unwrap();
    library.change_folder(id, from.clone(), properties("New"), None).unwrap();
    let before = library.folder_record(id);
    assert_eq!(before.version, 2);

    let changes = recorder(&library);
    library.change_folder(id, properties("New"), properties("New"), None).unwrap();
    // The same change from another window, and the cover it has.
    library.change_folder(id, from.clone(), properties("New"), None).unwrap();
    library.set_cover(id, Some(b"cover")).unwrap();
    assert_eq!(library.folder_record(id), before);
    assert!(changes.0.lock().unwrap().is_empty() && library.file_names().len() == 1);

    library.set_cover(id, None).unwrap();
    let before = library.folder_record(id);
    assert_eq!(before.version, 3);
    library.set_cover(id, None).unwrap();
    assert_eq!(library.folder_record(id), before);
}

/// A cover that is on its way from another device, or whose file is gone or damaged, gives way to the same one chosen here.
#[test]
fn the_cover_is_chosen_again_when_it_is_not_settled_or_not_there() {
    let library = library();
    let id = library.new_folder("Mine", None);
    library.set_cover(id, Some(b"cover")).unwrap();
    library.change_record(id, |folder: &mut FolderRecord| folder.awaited_cover_hash = Some("other".into()));
    library.set_cover(id, Some(b"cover")).unwrap();
    let record = library.folder_record(id);
    assert!(record.awaited_cover_hash.is_none() && record.version == 2);

    let file = || library.files.covers.join(library.folder_record(id).cover_file.unwrap());
    std::fs::remove_file(file()).unwrap();
    library.set_cover(id, Some(b"cover")).unwrap();
    assert_eq!(std::fs::read(file()).unwrap(), b"cover");
    std::fs::write(file(), b"cov").unwrap();
    library.set_cover(id, Some(b"cover")).unwrap();
    assert_eq!(std::fs::read(file()).unwrap(), b"cover");
    // The file has the bytes that are chosen, but the record tells other devices of another cover.
    std::fs::write(file(), b"other").unwrap();
    library.set_cover(id, Some(b"other")).unwrap();
    assert_eq!(library.folder_record(id).cover_hash, Some(sha256_hex(b"other")));
}

/// It has a date of its own, so it does not beat a name given on another device.
#[test]
fn continuous_playback_raises_no_version() {
    let library = library();
    let id = library.new_folder("Mine", None);
    let changes = recorder(&library);
    library.set_properties(id, FolderProperties { continuous_playback: false, ..properties("Mine") });
    let record = library.folder_record(id);
    assert!(!record.continuous_playback.value && record.continuous_playback.at.is_some());
    assert_eq!(record.version, 0);
    assert_eq!(changes.0.lock().unwrap().len(), 1);
}

// Deleting.

#[test]
fn a_folder_is_deleted_with_everything_inside() {
    let tree = tree();
    let entries = [tree.a, tree.b, tree.c, tree.d].map(|folder| {
        tree.set(folder, |folder| folder.version = 5);
        tree.library.new_entry(folder, "text")
    });
    tree.delete(tree.a);
    assert_eq!(tree.library.names(None), ["d"]);
    assert_eq!(
        (tree.library.count("entries"), tree.library.count("texts"), tree.library.count("tombstones")),
        (1, 1, 6)
    );
    // Those inside lose to one change made elsewhere, and hold only with the folder they are in.
    let [a, b, c] = [tree.a, tree.b, tree.c].map(|id| tree.library.tombstone(id).unwrap());
    assert_eq!((a.version, b.version, c.version), (Some(6), None, None));
    assert_eq!(c.with_folders.0, [FolderDeletion { folder: tree.b, version: 5, moved_at: None }]);
    let entry = tree.library.tombstone(entries[0]).unwrap();
    assert_eq!(entry.with_folders.0, [FolderDeletion { folder: tree.a, version: 0, moved_at: None }]);
}

#[test]
fn a_folder_that_changed_since_the_question_is_not_deleted() {
    let tree = tree();
    let (first, other) = (tree.library.new_entry(tree.c, "text"), tree.library.new_entry(tree.d, "other"));
    let agreed = tree.members(tree.a);
    // As many as before, and not the same.
    tree.library.move_entry(first, tree.d).unwrap();
    tree.library.move_entry(other, tree.c).unwrap();
    assert_eq!(tree.contents(tree.a), Contents { folders: 2, books: 0, entries: 1 });
    assert!(matches!(tree.library.delete_folder(tree.a, agreed), Err(Error::ContentsChanged)));
    tree.library.move_folder(tree.d, Some(tree.b)).unwrap();
    assert_ne!(tree.members(tree.a), agreed);
    assert_eq!(tree.library.count("folders"), 4);
}

#[test]
fn a_tree_with_a_book_is_deleted_whole_or_not_at_all() {
    let library = library();
    let outer = library.new_folder("Outer", None);
    let inner = library.new_folder("Inner", Some(outer));
    let entry = library.new_entry(inner, "one two three");
    let note = NewNote {
        entry,
        text: library.entry(entry).unwrap().text,
        start_offset: 4,
        end_offset: 7,
        comment: String::new(),
    };
    library.add_note(note).unwrap();
    let book = library.import(Some(inner)).unwrap().folder;
    let contents = library.folder(outer).unwrap().contents;
    assert_eq!(contents, Contents { folders: 1, books: 1, entries: 1 });
    let members = library.folder(outer).unwrap().members;
    let files = library.file_names();
    assert_eq!(files.len(), 3);

    library.refuse_to_store(true);
    assert!(library.delete_folder(outer, members).is_err());
    library.refuse_to_store(false);
    assert_eq!(library.file_names(), files);
    assert_eq!((library.count("folders"), library.count("entries"), library.count("tombstones")), (3, 4, 0));

    library.delete_folder(outer, members).unwrap();
    assert!(library.file_names().is_empty() && !library.files.book(book).exists());
    for table in ["folders", "books", "entries", "texts", "notes"] {
        assert_eq!(library.count(table), 0, "{table}");
    }
}

#[test]
fn an_entry_and_a_note_leave_tombstones_of_the_next_version() {
    let library = library();
    let entry = library.new_entry(library.new_folder("Mine", None), "one two three");
    let text = library.entry(entry).unwrap().text;
    let add = || {
        library
            .add_note(NewNote { entry, text: text.clone(), start_offset: 4, end_offset: 7, comment: "c".into() })
            .unwrap()
    };
    let (first, second) = (add(), add());
    let change = |from: &str, to: &str| TextChange { from: from.into(), to: to.into() };
    library.set_comment(first, change("c", "other")).unwrap();
    library.set_comment(first, change("c", "other")).unwrap();
    assert!(matches!(library.set_comment(first, change("c", "third")), Err(Error::ChangedMeanwhile)));
    library.delete_note(first).unwrap();
    assert_eq!(library.tombstone(first).unwrap().version, Some(3));
    assert!(matches!(library.delete_note(first), Err(Error::NoteDeleted)));

    library.edit_now(entry, Some("New"), None, false).unwrap();
    library.delete_entry(entry).unwrap();
    assert_eq!(library.tombstone(entry).unwrap().version, Some(2));
    // That of the entry covers its notes.
    assert!(library.tombstone(second).is_none() && library.notes(NotesScope::All).unwrap().is_empty());
}
