use std::cell::Cell;

use koro_book::{NoteTarget, Target};

use super::*;

#[test]
fn an_import_makes_the_book_its_chapters_and_its_files() {
    let library = library();
    let recorder = recorder(&library);
    let outcome = library.import(None).unwrap();
    assert_eq!((outcome.title.as_str(), outcome.chapter_count), ("Test Book", 3));

    let book = library.folder(outcome.folder).unwrap();
    assert_eq!((book.name.as_str(), book.kind, book.is_imported_book), ("Test Book", FolderKind::Book, true));
    assert_eq!((book.language.as_deref(), book.credits[0].name.as_str()), (Some("en"), "Ann Author"));
    assert_eq!(book.description.as_deref(), Some("About it."));
    assert_eq!(book.speech.unwrap().voice, "aoede");
    assert_eq!(std::fs::read(book.cover.unwrap()).unwrap(), [1, 2, 3, 4, 5]);

    let chapters = library.entries(book.id).unwrap();
    assert_eq!(chapters.iter().map(|c| c.title.as_str()).collect::<Vec<_>>(), ["One", "Two", "Chapter 3"]);
    assert_eq!(chapters.iter().map(|c| c.is_primary).collect::<Vec<_>>(), [true, true, false]);
    for chapter in &chapters {
        let text = library.document(chapter.id).unwrap().projection();
        assert_eq!((&chapter.text, chapter.text_length), (&text.identity(), text.length()));
    }
    assert!(library.document(chapters[0].id).unwrap().projection().text().starts_with("One\nLocal1 and far7."));

    let resources = library.open_book(book.id, OpeningPlace::Saved).unwrap().images;
    assert_eq!(resources.len(), 1);
    assert_eq!(std::fs::read(resources.values().next().unwrap()).unwrap(), [1, 2, 3, 4, 5]);
    let mut files = files_in(&library.files.book(book.id));
    files.sort();
    let mut expected = [sha256_hex(&[1, 2, 3, 4, 5]), "source.epub".into()];
    expected.sort();
    assert_eq!(files, expected);
    let told = recorder.0.lock().unwrap();
    assert!(told.len() == 1 && told[0].folders.contains(&book.id) && told[0].entries.len() == 3);
}

#[test]
fn links_contents_and_source_references_name_the_entries() {
    let library = library();
    let book = library.import(None).unwrap().folder;
    let chapters = library.entries(book).unwrap();
    let (one, two) = (chapters[0].id, chapters[1].id);
    let document = library.document(one).unwrap();
    let named = document.targets().into_iter().filter(|target| match target {
        Target::Link(koro_book::LinkTarget::Entry { entry, .. }) => *entry == two.to_string(),
        Target::Note(NoteTarget::Qualified { entry, .. }) => *entry == two.to_string(),
        _ => false,
    });
    assert_eq!(named.count(), 2);

    let rows = library.book(book).unwrap().rows;
    let shown = |row: &BookRow| (row.chapter.map(|number| chapters[number as usize].id), row.label.clone(), row.depth);
    assert_eq!(
        rows.iter().map(shown).collect::<Vec<_>>(),
        [(Some(one), "One".into(), 0), (Some(two), "Two".into(), 0), (Some(two), "Seven".into(), 1)]
    );
    let seven = &rows[2];
    assert!(rows[0].anchor.is_none() && seven.anchor.is_some());
    let text = library.document(two).unwrap().projection();
    let offset = library.anchor_offset(book, two, seven.anchor.as_ref().unwrap());
    assert_eq!(offset as usize, text.text().find("Seven is here.").unwrap());
    assert_eq!(library.anchor_offset(book, two, "none"), 0);

    let data = library.read(|store| BookRecord::find(store, book)).unwrap().unwrap().data.0;
    let to_seven = data.source_refs.iter().find(|r| r.fragment.as_deref() == Some("n7")).unwrap();
    assert!(to_seven.entry == two && to_seven.path == "O/two.xhtml" && to_seven.anchor == seven.anchor);
    assert_eq!(library.folder_record(book).book_data_hash, Some(data.hash().unwrap()));
}

#[test]
fn links_and_note_references_lead_to_their_places_and_texts() {
    let library = library();
    let book = library.import(None).unwrap().folder;
    let chapters = library.entries(book).unwrap();
    let (one, two) = (chapters[0].id, chapters[1].id);
    let text = library.document(one).unwrap().projection();
    let at = |words: &str| library.target_at(one, text.text().find(words).unwrap() as u32).unwrap();
    let note = |label: &str, text: &str| Some(TextTarget::Note { label: label.into(), text: text.into() });
    assert_eq!(at("1 and"), note("1", "The local note."));
    assert_eq!(at("7."), note("7", "Seven is here."));
    let next = Some(TextTarget::Place(ReadingPlace { entry: two, offset: 0 }));
    // Its last letter too, and not what comes after it.
    assert_eq!((at("Next"), at("t")), (next.clone(), next));
    assert_eq!((at("Local"), library.target_at(one, text.length()).unwrap()), (None, None));

    let entry = library.new_entry(library.new_folder("Mine", None), "See [this](https://example.org).");
    assert_eq!(library.target_at(entry, 5).unwrap(), Some(TextTarget::Url("https://example.org".into())));
    // A book is someone else's.
    for (address, opens) in [("MAILTO:a@example.org", true), ("tel:123", false), ("file:///etc/hosts", false)] {
        let entry = library.new_entry(library.new_folder("Mine", None), &format!("See [this]({address})."));
        assert_eq!(library.target_at(entry, 5).unwrap().is_some(), opens, "{address}");
    }
}

#[test]
fn progress_is_the_share_of_the_text_before_the_place() {
    let library = library();
    let book = library.import(None).unwrap().folder;
    let chapters = library.entries(book).unwrap();
    assert_eq!(library.book(book).unwrap().progress, 0.0);
    let (one, two) = (&chapters[0], &chapters[1]);
    library.save_reading_place(two.id, 0, &two.text).unwrap();
    let total = f64::from(one.text_length + two.text_length);
    assert_eq!(library.book(book).unwrap().progress, f64::from(one.text_length) / total);
    library.save_reading_place(two.id, two.text_length, &two.text).unwrap();
    assert_eq!(library.book(book).unwrap().progress, 1.0);
}

#[test]
fn a_text_file_is_an_entry_named_by_itself_or_by_the_file() {
    let library = library();
    let folder = library.new_folder("Mine", None);
    let add = |contents: &str| {
        let entry = library.add_text_file(folder, &library.staged(contents), "01. My text.md").unwrap();
        (library.entry(entry).unwrap().title, library.markdown(entry).unwrap())
    };
    assert_eq!(add("One **two**"), ("01. My text".into(), "One **two**".into()));
    assert_eq!(add("{title: \"Own\"}\nOne").0, "Own");
}

/// Stops at a step, or has no cover.
struct Stopping(Option<ImportStep>, Cell<f64>);

impl ImportObserver for Stopping {
    fn progress(&self, step: ImportStep, share: f64) -> bool {
        assert!(share >= self.1.replace(share), "progress goes back");
        self.0 != Some(step)
    }
    fn cover(&self, _: &Path) -> Option<Vec<u8>> {
        None
    }
}

#[test]
fn a_cancelled_import_leaves_nothing() {
    let library = library();
    let file = epub(library.root.path());
    for step in [ImportStep::Copying, ImportStep::Reading, ImportStep::SavingImages, ImportStep::Saving] {
        let result = library.import_book(request(file.clone(), None), &Stopping(Some(step), Cell::default()));
        assert!(result.unwrap_err().is_cancelled());
        assert!(library.folders().unwrap().is_empty() && library.count("entries") == 0);
        assert_eq!(std::fs::read_dir(&library.files.books).unwrap().count(), 0);
    }
    let outcome = library.import_book(request(file, None), &Stopping(None, Cell::default())).unwrap();
    assert_eq!(library.folder(outcome.folder).unwrap().cover, None);
}

#[test]
fn an_import_that_fails_leaves_nothing() {
    let library = library();
    let file = library.staged("not a zip");
    let error = library.import_book(request(file, None), &Importing).unwrap_err();
    assert!(error.to_string().contains("not a readable EPUB"));

    library.refuse_to_store(true);
    assert!(library.import(None).is_err());
    library.refuse_to_store(false);
    assert!(library.folders().unwrap().is_empty() && library.file_names().is_empty());
    assert_eq!(std::fs::read_dir(&library.files.books).unwrap().count(), 0);
}

#[test]
fn a_book_goes_into_its_folder_or_to_the_top_when_that_is_gone() {
    let library = library();
    let folder = library.new_folder("Mine", None);
    let book = library.import(Some(folder)).unwrap().folder;
    assert_eq!(library.folder(book).unwrap().parent, Some(folder));
    for parent in [Uuid::new_v4(), book] {
        let other = library.import(Some(parent)).unwrap().folder;
        assert_eq!(library.folder(other).unwrap().parent, None);
    }
}

#[test]
fn a_chapter_whose_document_is_damaged_is_an_error_and_the_others_open() {
    let library = library();
    let book = library.import(None).unwrap().folder;
    let chapters = library.entries(book).unwrap();
    let one = chapters[0].id;
    let replace = |json: &str, fixes_hash: bool| {
        library
            .change(|change| {
                change.execute("UPDATE texts SET source = ? WHERE entry_id = ?", (json.as_bytes(), one))?;
                if fixes_hash {
                    change.execute("UPDATE entries SET source_hash = ? WHERE id = ?", (sha(json), one))?;
                }
                Ok(())
            })
            .unwrap();
        library.document(one).unwrap_err()
    };
    assert!(matches!(replace("{}", false), Error::DamagedText));
    assert!(matches!(replace("not json", true), Error::UnreadableDocument(_)));
    // Never read as if it were of this version.
    assert!(replace(r#"{"version":99}"#, true).to_string().contains("99"));
    library.change(|change| Ok(change.execute("DELETE FROM texts WHERE entry_id = ?", [one])?)).unwrap();
    assert!(matches!(library.document(one), Err(Error::MissingText)));
    assert_eq!(library.anchor_offset(book, one, "any"), 0);
    assert!(library.document(chapters[1].id).unwrap().projection().text().contains("Second chapter text."));
}

#[test]
fn contents_of_any_depth_can_be_read_again() {
    let library = library();
    let depth = 100;
    let open: String = (0..depth).map(|n| format!(r#"<li><span>Level {n}</span><ol>"#)).collect();
    let nav = format!(r#"{open}<li><a href="two.xhtml">Last</a></li>{}"#, "</ol></li>".repeat(depth));
    let file = epub_of(library.root.path(), "", &nav);
    let book = library.import_book(request(file, None), &Importing).unwrap().folder;
    fn labels(items: &[ContentsItem], found: &mut Vec<String>) -> usize {
        let deepest = items.iter().map(|item| {
            found.push(item.label.clone());
            labels(&item.children, found)
        });
        deepest.max().map_or(0, |deepest| deepest + 1)
    }
    let mut found = vec![];
    let stored = library.read(|store| BookRecord::find(store, book)).unwrap().unwrap().data.0.contents;
    assert_eq!(labels(&stored, &mut found), 32);
    let expected: Vec<_> = (0..depth).map(|n| format!("Level {n}")).chain(["Last".into()]).collect();
    assert_eq!(found, expected);
    assert_eq!(library.open_book(book, OpeningPlace::Saved).unwrap().images.len(), 1);
}

/// An app that fails when it is told of the book has it all the same.
#[test]
fn a_stored_book_keeps_its_files_whatever_the_observer_does() {
    struct Failing;
    impl Observer for Failing {
        fn changed(&self, _: Changes) {
            panic!("in the app");
        }
    }
    let library = library();
    library.set_observer(Some(Arc::new(Failing)));
    let import = std::panic::AssertUnwindSafe(|| library.import(None));
    assert!(std::panic::catch_unwind(import).is_err());
    let book = library.folders().unwrap().remove(0).id;
    assert_eq!(files_in(&library.files.book(book)).len(), 2);
}
