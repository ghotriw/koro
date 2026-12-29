//! What an edit does to notes, places and timings.

use super::*;

struct Edited {
    library: Fixture,
    entry: Uuid,
}

fn entry_with(body: &str) -> Edited {
    let library = library();
    let entry = library.new_entry(library.new_folder("Mine", None), body);
    Edited { library, entry }
}

impl Edited {
    fn text(&self) -> TextIdentity {
        self.library.entry(self.entry).unwrap().text
    }

    fn note(&self, start_offset: u32, end_offset: u32) -> Uuid {
        let new = NewNote { entry: self.entry, text: self.text(), start_offset, end_offset, comment: "mine".into() };
        self.library.add_note(new).unwrap()
    }

    fn edit(&self, body: &str) {
        self.library.edit_now(self.entry, None, Some(body), false).unwrap();
    }

    fn range(&self, note: Uuid) -> Option<(u32, u32)> {
        let notes = self.library.notes_of(self.entry);
        notes.into_iter().find(|found| found.id == note).unwrap().range
    }

    /// As a note that comes from another device, made in a text this one never had.
    fn made_elsewhere(&self, note: Uuid) {
        self.library.change_record(note, |note: &mut NoteRecord| note.text.hash = "older".into());
    }
}

#[test]
fn a_note_keeps_the_words_it_was_made_of() {
    let edited = entry_with("Читаю 📖 **книгу** дома");
    let note = edited.note(6, 14);
    let shown = &edited.library.notes_of(edited.entry)[0];
    assert_eq!((shown.id, shown.quote.as_str(), shown.range), (note, "📖 книгу", Some((6, 14))));
    let add = |text, start_offset, end_offset| {
        edited.library.add_note(NewNote { entry: edited.entry, text, start_offset, end_offset, comment: String::new() })
    };
    // Half an emoji, nothing, and beyond the end.
    for (start, end) in [(7, 9), (6, 6), (9, 6), (6, 99)] {
        assert!(matches!(add(edited.text(), start, end), Err(Error::OutsideText)), "{start} {end}");
    }
    let other = TextIdentity { version: 1, hash: "other".into() };
    assert!(matches!(add(other, 6, 14), Err(Error::OtherText)));
}

#[test]
fn a_note_of_another_text_is_found_by_its_quote() {
    let edited = entry_with("the cat sat. target there");
    let note = edited.note(13, 19);
    edited.made_elsewhere(note);
    assert_eq!(edited.range(note), None);
    edited.edit("so the cat sat. target there");
    assert_eq!(edited.range(note), Some((16, 22)));
}

#[test]
fn a_note_whose_words_are_gone_keeps_its_quote() {
    let edited = entry_with("intro here. target there");
    let note = edited.note(12, 18);
    edited.edit("something else entirely");
    let shown = &edited.library.notes_of(edited.entry)[0];
    assert_eq!((shown.range, shown.quote.as_str(), shown.comment.as_str()), (None, "target", "mine"));
    // It comes back with them, and its version never moved.
    edited.edit("a target again");
    assert_eq!(edited.range(note), Some((2, 8)));
    assert_eq!(edited.library.read(|store| NoteRecord::find(store, note)).unwrap().unwrap().version, 1);
}

#[test]
fn formatting_leaves_notes_and_places_alone() {
    let edited = entry_with("intro here. target there");
    let (note, text) = (edited.note(12, 18), edited.text());
    edited.library.save_reading_place(edited.entry, 6, &text).unwrap();
    edited.edit("intro here. **target** there");
    assert_eq!(edited.range(note), Some((12, 18)));
    assert_eq!(edited.library.entry(edited.entry).unwrap().place, Some(6));
    assert_eq!(edited.text(), text);
}

#[test]
fn a_repeated_quote_is_not_guessed() {
    let edited = entry_with("the cat sat. the cat ran.");
    let note = edited.note(0, 7);
    edited.made_elsewhere(note);
    edited.edit("a dog sat. the cat ran. the cat sat.");
    assert_eq!(edited.range(note), None);

    // Not even at its old place: what was done to the text is not known.
    let edited = entry_with("the cat sat. the cat ran.");
    let note = edited.note(13, 20);
    edited.made_elsewhere(note);
    edited.edit("the cat sat. the cat ran!");
    assert_eq!(edited.range(note), None);

    // Occurrences that overlap are two.
    let edited = entry_with("- aaa b");
    let note = edited.note(0, 2);
    edited.edit("- b aaa");
    assert_eq!(edited.range(note), None);
}

#[test]
fn a_common_quote_moves_with_the_text_before_it() {
    let edited = entry_with("the end of the road and the sea");
    let note = edited.note(11, 14);
    edited.edit("so the end of the road and the sea");
    assert_eq!(edited.range(note), Some((14, 17)));
}

#[test]
fn an_edit_that_touches_a_note_leaves_it_its_only_occurrence() {
    let edited = entry_with("aaa target bbb");
    let note = edited.note(4, 10);
    edited.edit("aaa tar target get bbb");
    assert_eq!(edited.range(note), Some((8, 14)));
}

#[test]
fn an_edit_that_changes_nothing_is_none() {
    let edited = entry_with("one two");
    edited.edit("one two three");
    edited.library.edit_now(edited.entry, Some("Title"), None, false).unwrap();
    let before = edited.library.entry_record(edited.entry);
    let changes = recorder(&edited.library);
    edited.library.edit_now(edited.entry, Some("Title"), Some("one two three"), false).unwrap();
    // The same edit from another window.
    let change = |from: &str, to: &str| Some(TextChange { from: from.into(), to: to.into() });
    edited
        .library
        .edit_entry(edited.entry, change("Entry", "Title"), change("one two", "one two three"), false)
        .unwrap();
    assert_eq!(edited.library.entry_record(edited.entry), before);
    assert!(changes.0.lock().unwrap().is_empty());
    // One that starts from another text is still refused.
    let late = edited.library.edit_entry(edited.entry, None, change("one two", "one"), false);
    assert!(matches!(late, Err(Error::ChangedMeanwhile)));
}

#[test]
fn an_edit_counts_as_one_of_the_text() {
    let edited = entry_with("one two");
    edited.edit("one two three");
    let record = edited.library.entry_record(edited.entry);
    assert_eq!((record.version, record.text_version, record.text_length), (1, 1, 13));
    assert!(record.text_updated_at.is_some());
    assert_eq!(edited.library.markdown(edited.entry).unwrap(), "one two three");
    edited.library.edit_now(edited.entry, Some("Title"), None, false).unwrap();
    assert_eq!(edited.library.entry_record(edited.entry).text_version, 2);
    // Audio and places raise no version of the text.
    edited.library.save_reading_place(edited.entry, 4, &edited.text()).unwrap();
    assert_eq!(edited.library.entry_record(edited.entry).version, 2);
}

#[test]
fn an_edit_that_cannot_be_stored_changes_nothing() {
    let edited = entry_with("one two three");
    let note = edited.note(4, 7);
    let (before, text) = (edited.library.entry_record(edited.entry), edited.text());
    edited.library.refuse_to_store(true);
    assert!(edited.library.edit_now(edited.entry, None, Some("other"), false).is_err());
    edited.library.refuse_to_store(false);
    assert_eq!(edited.library.entry_record(edited.entry), before);
    assert_eq!(edited.range(note), Some((4, 7)));
    assert_eq!(edited.library.current_offset(edited.entry, 4, &text), Some(4));
}

/// Two windows with one entry: the second one does not take the change of the first away unasked.
#[test]
fn an_edit_of_a_text_that_changed_meanwhile_is_refused() {
    let edited = entry_with("one");
    let (library, id) = (&edited.library, edited.entry);
    let change = |from: &str, to: &str| Some(TextChange { from: from.into(), to: to.into() });
    library.edit_entry(id, None, change("one", "first"), false).unwrap();
    let before = library.entry_record(id);
    let second = library.edit_entry(id, change("Entry", "Title"), change("one", "second"), false);
    assert!(matches!(second, Err(Error::ChangedMeanwhile)));
    assert_eq!(library.entry_record(id), before);
    // The other field, the same change, and one that knows of the first are none that would lose anything.
    library.edit_entry(id, change("Entry", "Title"), None, false).unwrap();
    library.edit_entry(id, None, change("one", "first"), false).unwrap();
    library.edit_entry(id, None, change("first", "second"), false).unwrap();
    assert_eq!(library.markdown(id).unwrap(), "second");
}

/// A recording can come long after the text.
#[test]
fn directives_stay_in_the_source_and_out_of_the_text() {
    let library = library();
    let folder = library.new_folder("Mine", None);
    let source =
        "{title: \"Lesson 1\"}\n{skip: \"0:05\"}\n\nHello.\n\n{unspoken}\nVocabulary\n{endunspoken}\n\nGoodbye.";
    let file = library.staged(&source.replace('\n', "\r\n"));
    let entry = library.add_text_file(folder, &file, "x.txt").unwrap();
    assert_eq!(library.entry(entry).unwrap().title, "Lesson 1");
    assert_eq!(library.markdown(entry).unwrap(), source);
    assert_eq!(library.document(entry).unwrap().projection().text(), "Hello.\nVocabulary\nGoodbye.");
    // Another directive is no other text.
    let text = library.entry(entry).unwrap().text;
    library.edit_now(entry, None, Some(&source.replace("0:05", "0:09")), false).unwrap();
    assert_eq!(library.entry(entry).unwrap().text, text);
    // One that makes no sense is text.
    let entry = library.new_entry(folder, "{json: 1}\nrest");
    assert_eq!(library.document(entry).unwrap().projection().text(), "{json: 1}\nrest");
}

// Places.

#[test]
fn the_reading_place_is_that_of_its_text() {
    let edited = entry_with("one two three");
    let place = || edited.library.entry(edited.entry).unwrap().place;
    let text = edited.text();
    assert_eq!(place(), None);
    edited.library.save_reading_place(edited.entry, 8, &text).unwrap();
    assert_eq!(place(), Some(8));
    // The end would mean that it was played through.
    edited.library.save_reading_place(edited.entry, 500, &text).unwrap();
    assert_eq!(place(), Some(12));
    // It moves with the words around it, and an edit is no reading.
    let at = || edited.library.entry_record(edited.entry).place.unwrap().at;
    edited.library.save_reading_place(edited.entry, 8, &text).unwrap();
    let before = at();
    edited.edit("so one two three");
    assert_eq!((place(), at()), (Some(11), before));
    edited.edit("other");
    assert_eq!(place(), Some(0));
    edited.edit("");
    assert_eq!(place(), None);
}

/// Half an emoji is no place.
#[test]
fn a_place_is_never_inside_a_character() {
    let edited = entry_with("a😀b😀");
    let text = edited.text();
    for (offset, expected) in [(1, 1), (2, 1), (3, 3), (5, 4), (6, 4), (99, 4)] {
        edited.library.save_reading_place(edited.entry, offset, &text).unwrap();
        assert_eq!(edited.library.entry(edited.entry).unwrap().place, Some(expected), "{offset}");
    }
}

#[test]
fn an_open_reader_keeps_its_place_over_an_edit() {
    let edited = entry_with("one two three");
    let old = edited.text();
    edited.edit("zero one 2 three");
    let now = |offset| edited.library.current_offset(edited.entry, offset, &old);
    // The end moved with its text; "two" was touched, so its place is where the change begins.
    assert_eq!((now(9), now(4)), (Some(12), Some(0)));
    let unknown = TextIdentity { version: 1, hash: "unknown".into() };
    assert!(matches!(edited.library.save_reading_place(edited.entry, 1, &unknown), Err(Error::OtherText)));

    edited.library.save_reading_place(edited.entry, 9, &old).unwrap();
    assert_eq!(edited.library.entry(edited.entry).unwrap().place, Some(12));
    // What the reader shows moves with the edit, whatever is stored.
    assert_eq!(now(4), Some(0));
}

#[test]
fn an_observer_can_carry_a_place_over_the_edit_it_is_told_of() {
    struct Reader(Mutex<Option<u32>>, std::sync::Weak<Library>, Uuid, TextIdentity);
    impl Observer for Reader {
        fn changed(&self, _: Changes) {
            let offset = self.1.upgrade().unwrap().current_offset(self.2, 4, &self.3);
            *self.0.lock().unwrap() = offset;
        }
    }
    let root = tempfile::tempdir().unwrap();
    let library = Arc::new(Library::open(root.path()).unwrap());
    let entry = library.new_entry(library.new_folder("Mine", None), "one two");
    let text = library.entry(entry).unwrap().text;
    let reader = Arc::new(Reader(Mutex::default(), Arc::downgrade(&library), entry, text));
    library.set_observer(Some(reader.clone()));
    library.edit_now(entry, None, Some("so one two"), false).unwrap();
    assert_eq!(*reader.0.lock().unwrap(), Some(7));
}

#[test]
fn a_collection_resumes_at_an_entry_and_a_book_at_its_place() {
    let library = library();
    let folder = library.new_folder("Mine", None);
    let entry = library.new_entry(folder, "text");
    library.set_last_entry(entry).unwrap();
    assert_eq!(library.folder(folder).unwrap().last_entry, Some(entry));

    // One that went elsewhere, or is gone, is nothing to resume.
    let other = library.new_folder("Other", None);
    library.move_entry(entry, other).unwrap();
    assert_eq!(library.folder(folder).unwrap().last_entry, None);
    library.set_last_entry(entry).unwrap();
    library.delete_entry(entry).unwrap();
    assert_eq!(library.folder(other).unwrap().last_entry, None);

    let book = library.import(None).unwrap().folder;
    let chapters = library.entries(book).unwrap();
    let (two, auxiliary) = (&chapters[1], &chapters[2]);
    library.set_last_entry(two.id).unwrap();
    library.save_reading_place(auxiliary.id, 2, &auxiliary.text).unwrap();
    let shown = library.folder(book).unwrap();
    assert_eq!((shown.last_entry, shown.reading_place), (None, None));

    library.save_reading_place(two.id, 5, &two.text).unwrap();
    assert_eq!(library.folder(book).unwrap().reading_place, Some(ReadingPlace { entry: two.id, offset: 5 }));
    let stored = library.folder_record(book).reading_place;
    // The same place again is no newer one.
    library.save_reading_place(two.id, 5, &two.text).unwrap();
    assert_eq!(library.folder_record(book).reading_place, stored);
    library.save_reading_place(two.id, 9999, &two.text).unwrap();
    assert_eq!(library.folder(book).unwrap().reading_place.unwrap().offset, two.text_length);
    assert_eq!(library.names(None)[0], "Test Book");
}

#[test]
fn the_editor_reads_the_title_and_source_together() {
    let Edited { library, entry } = entry_with("Before");
    library.edit_now(entry, Some(" Revised "), Some("**After**"), false).unwrap();
    let both = library.entry_for_editing(entry).unwrap();
    assert_eq!((both.title.as_str(), both.markdown.as_str()), (" Revised ", "**After**"));
    library.delete_entry(entry).unwrap();
    assert!(matches!(library.entry_for_editing(entry), Err(Error::EntryDeleted)));
}

#[test]
fn a_draft_can_be_added_once_even_after_an_edit_or_deletion() {
    let library = library();
    let folder = library.new_folder("Mine", None);
    let id = Uuid::new_v4();
    let add = || library.add_entry(folder, "First".into(), "Body", Some(id));
    assert_eq!(add().unwrap(), id);
    library.edit_now(id, Some("Other"), Some("Revised"), false).unwrap();
    assert_eq!(add().unwrap(), id);
    assert_eq!(library.entries(folder).unwrap().len(), 1);
    let saved = library.entry_for_editing(id).unwrap();
    assert_eq!((saved.title.as_str(), saved.markdown.as_str()), ("Other", "Revised"));
    library.delete_entry(id).unwrap();
    assert!(matches!(add(), Err(Error::EntryDeleted)));
    assert!(library.entries(folder).unwrap().is_empty());
}
