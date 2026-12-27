use rusqlite::Connection;

use super::*;

#[test]
fn a_library_is_there_again_when_it_is_opened_again() {
    let root = tempfile::tempdir().unwrap();
    let (folder, entry) = {
        let library = Library::open(root.path()).unwrap();
        let folder = library.new_folder("Mine", None);
        (folder, library.new_entry(folder, "# Title\n\ntext"))
    };
    let library = Library::open(root.path()).unwrap();
    assert_eq!(library.folder(folder).unwrap().name, "Mine");
    assert_eq!(library.markdown(entry).unwrap(), "# Title\n\ntext");
    assert_eq!(library.document(entry).unwrap().projection().text(), "Title\ntext");
}

#[test]
fn a_store_of_another_format_is_left_until_the_user_starts_over() {
    let fixture = library();
    let folder = fixture.new_folder("Mine", None);
    fixture.set_cover(folder, Some(b"cover")).unwrap();
    let Fixture { library, root } = fixture;
    let files = library.files.clone();
    drop(library);
    let store = root.path().join(store::FILE_NAME);
    Connection::open(&store).unwrap().pragma_update(None, "user_version", 99).unwrap();
    std::fs::write(root.path().join("other.txt"), "x").unwrap();

    assert!(matches!(Library::open(root.path()), Err(Error::OtherFormat { found: 99 })));
    assert_eq!(files_in(&files.covers).len(), 1);

    let library = Library::start_over(root.path()).unwrap();
    assert!(library.folders().unwrap().is_empty() && !files.covers.exists());
    assert!(root.path().join("other.txt").exists());
}

#[test]
fn a_file_that_is_no_store_is_an_error_and_stays() {
    let root = tempfile::tempdir().unwrap();
    let store = root.path().join(store::FILE_NAME);
    std::fs::write(&store, "this is no database, however long it goes on".repeat(100)).unwrap();
    assert!(matches!(Library::open(root.path()), Err(Error::Database(_))));
    assert!(std::fs::read_to_string(&store).unwrap().starts_with("this is no database"));

    // Another program's database.
    std::fs::remove_file(&store).unwrap();
    Connection::open(&store).unwrap().execute_batch("CREATE TABLE theirs (id)").unwrap();
    assert!(matches!(Library::open(root.path()), Err(Error::OtherFormat { found: 0 })));
}

/// The files of a lost store are not a new store's to delete.
#[test]
fn a_new_store_leaves_the_files_of_a_lost_one() {
    let Fixture { library, root } = library();
    let folder = library.new_folder("Mine", None);
    library.set_cover(folder, Some(b"cover")).unwrap();
    let covers = library.files.covers.clone();
    drop(library);
    store::paths(root.path()).iter().for_each(|path| drop(std::fs::remove_file(path)));

    for _ in 0..2 {
        assert!(Library::open(root.path()).unwrap().folders().unwrap().is_empty());
    }
    assert_eq!(files_in(&covers).len(), 1);
}

#[test]
fn files_nothing_names_are_removed_when_the_library_is_opened() {
    let Fixture { library, root } = library();
    let folder = library.new_folder("Mine", None);
    library.set_cover(folder, Some(b"cover")).unwrap();
    let named = library.file_names();
    let files = library.files.clone();
    drop(library);
    std::fs::write(files.audio.join("a.m4a"), "x").unwrap();
    std::fs::write(files.covers.join("b.jpg"), "x").unwrap();
    std::fs::create_dir(files.book(Uuid::new_v4())).unwrap();

    let library = Library::open(root.path()).unwrap();
    assert_eq!(library.file_names(), named);
    assert_eq!(std::fs::read_dir(&files.books).unwrap().count(), 0);
}

#[test]
fn a_library_is_open_once_and_free_again_when_it_is_closed() {
    let Fixture { library, root } = library();
    let folder = library.new_folder("Mine", None);
    let detour = root.path().join("Files").join("..");
    for path in [root.path(), &detour] {
        assert!(matches!(Library::open(path), Err(Error::InUse)));
        assert!(matches!(Library::start_over(path), Err(Error::InUse)));
    }
    assert!(library.folder(folder).is_ok());
    drop(library);
    // One that cannot be opened gives the folder back too.
    let store = root.path().join(store::FILE_NAME);
    let set = |format: i64| Connection::open(&store).unwrap().pragma_update(None, "user_version", format).unwrap();
    set(99);
    for _ in 0..2 {
        assert!(matches!(Library::open(root.path()), Err(Error::OtherFormat { .. })));
    }
    set(store::FORMAT);
    assert!(Library::open(root.path()).unwrap().folder(folder).is_ok());
}

/// What a second one did to the files of an import.
#[test]
fn a_second_library_does_not_take_the_files_of_an_import() {
    struct Opening(PathBuf);
    impl ImportObserver for Opening {
        fn progress(&self, step: ImportStep, _: f64) -> bool {
            step != ImportStep::Saving || matches!(Library::open(&self.0), Err(Error::InUse))
        }
        fn cover(&self, _: &Path) -> Option<Vec<u8>> {
            None
        }
    }
    let library = library();
    let file = epub(library.root.path());
    let book = library.import_book(request(file, None), &Opening(library.root.path().into())).unwrap().folder;
    assert_eq!(files_in(&library.files.book(book)).len(), 2);
}

/// A long import holds up no screen.
#[test]
fn the_library_is_read_while_a_change_is_made() {
    let library = library();
    library.new_folder("Before", None);
    library
        .change(|change| {
            change.execute("UPDATE folders SET name = 'After'", [])?;
            assert_eq!(library.names(None), ["Before"]);
            Ok(())
        })
        .unwrap();
    assert_eq!(library.names(None), ["After"]);
}

#[test]
fn changes_are_told_once_they_are_stored_and_the_observer_can_read() {
    struct Reader(Mutex<Vec<String>>, std::sync::Weak<Library>);
    impl Observer for Reader {
        fn changed(&self, _: Changes) {
            // Neither a read nor a change may wait for the call that told of it.
            let library = self.1.upgrade().unwrap();
            let names = library.names(None);
            if names == ["One"] {
                library.new_folder("Two", None);
            }
            self.0.lock().unwrap().push(names.join(" "));
        }
    }
    let root = tempfile::tempdir().unwrap();
    let library = Arc::new(Library::open(root.path()).unwrap());
    let reader = Arc::new(Reader(Mutex::default(), Arc::downgrade(&library)));
    library.set_observer(Some(reader.clone()));
    library.new_folder("One", None);
    let mut told = reader.0.lock().unwrap().clone();
    told.sort();
    assert_eq!(told, ["One", "Two One"]);
}

#[test]
fn a_change_that_fails_is_undone_with_its_files_and_not_told() {
    let library = library();
    let id = library.new_folder("Before", None);
    library.set_cover(id, Some(b"old")).unwrap();
    let files = library.file_names();
    let recorder = recorder(&library);

    library.refuse_to_store(true);
    assert!(matches!(library.set_cover(id, Some(b"new")), Err(Error::Database(_))));
    library.refuse_to_store(false);
    let failed: Result<()> = library.change(|change: &mut Change| {
        change.add_cover(b"new")?;
        Err(Error::OtherText)
    });
    assert!(matches!(failed, Err(Error::OtherText)));
    assert_eq!(library.file_names(), files);
    assert!(recorder.0.lock().unwrap().is_empty());

    library.set_cover(id, Some(b"new")).unwrap();
    assert!(library.file_names().len() == 1 && library.file_names() != files);
    assert_eq!(std::fs::read(library.folder(id).unwrap().cover.unwrap()).unwrap(), b"new");
    assert_eq!(library.folder_record(id).cover_hash, Some(sha("new")));
    let told = recorder.0.lock().unwrap();
    assert!(told.len() == 1 && told[0].folders.contains(&id));
}
