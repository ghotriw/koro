//! What a screen is given, and that its parts belong together.

use super::*;

fn note(library: &Library, entry: &Entry, start: u32) -> Uuid {
    let (text, comment) = (entry.text.clone(), String::new());
    library.add_note(NewNote { entry: entry.id, text, start_offset: start, end_offset: start + 1, comment }).unwrap()
}

#[test]
fn a_book_opens_where_it_was_left_or_where_it_is_asked_to() {
    let library = library();
    let book = library.import(None).unwrap().folder;
    let chapters = library.entries(book).unwrap();
    let open = |place| library.open_book(book, place).unwrap();
    let new = open(OpeningPlace::Saved);
    assert_eq!((new.title.as_str(), new.book, new.place), ("Test Book", Some(book), None));
    assert!(new.entry.is_none() && new.images.len() == 1);

    library.save_reading_place(chapters[1].id, 3, &chapters[1].text).unwrap();
    assert_eq!(open(OpeningPlace::Saved).place, Some(ReadingPlace { entry: chapters[1].id, offset: 3 }));
    // Whatever place the chapter had.
    let start = open(OpeningPlace::Chapter { entry: chapters[1].id, anchor: None });
    assert_eq!(start.place, Some(ReadingPlace { entry: chapters[1].id, offset: 0 }));
    assert!(matches!(library.open_book(Uuid::new_v4(), OpeningPlace::Saved), Err(Error::FolderDeleted)));
}

#[test]
fn an_entry_opens_on_its_own_and_knows_its_book() {
    let library = library();
    let book = library.import(None).unwrap().folder;
    let auxiliary = library.entries(book).unwrap().remove(2);
    library.save_reading_place(auxiliary.id, 2, &auxiliary.text).unwrap();
    let open = library.open_entry(auxiliary.id, OpeningPlace::Saved).unwrap();
    assert_eq!((open.book, open.images.len(), open.text.text.as_str()), (Some(book), 1, "Third."));
    assert_eq!(open.place, Some(ReadingPlace { entry: auxiliary.id, offset: 2 }));

    let entry = library.new_entry(library.new_folder("Mine", None), "text");
    let open = library.open_entry(entry, OpeningPlace::Saved).unwrap();
    assert_eq!((open.title.as_str(), open.book, open.place), ("Entry", None, None));
    assert!(!open.entry.unwrap().reads_in_book && open.images.is_empty());
    library.delete_entry(entry).unwrap();
    assert!(matches!(library.open_entry(entry, OpeningPlace::Saved), Err(Error::EntryDeleted)));
}

/// While another thread edits the entry, its text, its identity and the place in it are never of two texts.
#[test]
fn the_parts_of_an_open_text_belong_together() {
    let library = library();
    let entry = library.new_entry(library.new_folder("Mine", None), "start target");
    let first = library.entry(entry).unwrap().text;
    // Inside the word: at its start it could stay before what is put there.
    library.save_reading_place(entry, 7, &first).unwrap();
    let is_done = std::sync::atomic::AtomicBool::new(false);
    std::thread::scope(|scope| {
        scope.spawn(|| {
            for number in 1..150_u32 {
                let body = format!("start {}target", "word ".repeat(number as usize % 7));
                library.edit_now(entry, None, Some(&body), false).unwrap();
            }
            is_done.store(true, std::sync::atomic::Ordering::Relaxed);
        });
        let mut known = library.open_entry(entry, OpeningPlace::Saved).unwrap();
        while !is_done.load(std::sync::atomic::Ordering::Relaxed) {
            let saved = library.open_entry(entry, OpeningPlace::Saved).unwrap();
            let made_in = known.text.chapters[0].text.clone().unwrap();
            let again = library.reopen_entry(entry, known.place.unwrap().offset, &made_in).unwrap();
            for open in [&saved, &again] {
                let shown = open.entry.as_ref().unwrap();
                assert_eq!(open.text.chapters[0].text.as_ref(), Some(&shown.text));
                assert_eq!(&open.text.text[open.place.unwrap().offset as usize..], "arget");
            }
            known = again;
        }
    });
}

#[test]
fn a_book_shows_its_contents_and_where_it_is_resumed() {
    let library = library();
    // Items that lead nowhere: one above another that does, one alone, and one above another like it.
    let nav = r#"<li><span>Part</span><ol><li><a href="two.xhtml">Two</a></li></ol></li><li><span>Alone</span></li><li><span>Empty</span><ol><li><span>Inside</span></li></ol></li>"#;
    let file = epub_of(library.root.path(), "", nav);
    let book = library.import_book(request(file, None), &Importing).unwrap().folder;
    let page = library.book(book).unwrap();
    let rows: Vec<_> = page.rows.iter().map(|row| (row.label.as_str(), row.depth, row.chapter)).collect();
    assert_eq!(rows, [("Part", 0, None), ("Two", 1, Some(1))]);

    let chapters = library.entries(book).unwrap();
    assert_eq!((page.folder.id, &page.chapters, page.resumed), (book, &chapters, Some(0)));
    library.save_reading_place(chapters[1].id, 3, &chapters[1].text).unwrap();
    assert_eq!(library.book(book).unwrap().resumed, Some(1));

    library.delete_folder(book, library.folder(book).unwrap().members).unwrap();
    assert!(matches!(library.book(book), Err(Error::FolderDeleted)));
}

#[test]
fn a_book_without_contents_shows_its_chapters() {
    let library = library();
    let file = epub_of(library.root.path(), "", "<li><span>Nowhere</span></li>");
    let book = library.import_book(request(file, None), &Importing).unwrap().folder;
    let page = library.book(book).unwrap();
    let shown: Vec<_> = page.rows.iter().map(|row| (row.chapter, row.label.as_str())).collect();
    let expected: Vec<_> = (0..).map(Some).zip(page.chapters.iter().map(|chapter| chapter.title.as_str())).collect();
    assert_eq!((shown, page.chapters.len()), (expected, 3));
}

#[test]
fn notes_are_under_their_chapters_and_the_latest_whole_comes_first() {
    let library = library();
    let book = library.import(None).unwrap().folder;
    let chapters = library.entries(book).unwrap();
    let folder = library.new_folder("Mine", None);
    let entry = library.entry(library.new_entry(folder, "text")).unwrap();
    let ids = [
        note(&library, &chapters[2], 0),
        note(&library, &chapters[0], 5),
        note(&library, &entry, 0),
        note(&library, &chapters[0], 1),
    ];
    // One that came from another device before its entry.
    let early = note(&library, &entry, 1);
    let missing = Uuid::new_v4();
    library.change_record(early, |note: &mut NoteRecord| note.entry_id = missing);
    for (number, id) in ids.into_iter().chain([early]).enumerate() {
        library.change_record(id, |note: &mut NoteRecord| note.created_at = Time(number as i64));
    }
    let shown = |scope| -> Vec<_> {
        let sections = library.notes(scope).unwrap().into_iter();
        sections.map(|s| (s.id, s.book, s.notes.into_iter().map(|note| note.id).collect::<Vec<_>>())).collect()
    };
    let of_book = [
        (chapters[0].id, Some("Test Book".to_owned()), vec![ids[3], ids[1]]),
        (chapters[2].id, Some("Test Book".to_owned()), vec![ids[0]]),
    ];
    let of_entry = (entry.id, None, vec![ids[2]]);
    assert_eq!(shown(NotesScope::Book(book)), of_book);
    assert_eq!(shown(NotesScope::Entry(entry.id)), std::slice::from_ref(&of_entry));
    let [one, two] = of_book;
    assert_eq!(shown(NotesScope::All), [(missing, None, vec![early]), one, two, of_entry]);
    assert!(library.notes(NotesScope::All).unwrap()[0].entry.is_none());

    // One entry does not bring the other chapters of its book.
    assert_eq!(shown(NotesScope::Entry(chapters[2].id)).len(), 1);
    library.delete_entry(entry.id).unwrap();
    assert!(shown(NotesScope::Entry(entry.id)).is_empty());
}
