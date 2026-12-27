//! What the screens are told of a change.

use std::collections::HashSet;

use super::*;

fn ids(ids: &[Uuid]) -> HashSet<Uuid> {
    ids.iter().copied().collect()
}

struct Told {
    library: Fixture,
    recorder: Arc<Recorder>,
}

impl Told {
    fn new() -> Self {
        let library = library();
        // Activity is dated: with a clock that stands still a folder changes only when something else in it does.
        library.set_time(1_000);
        let recorder = recorder(&library);
        Self { library, recorder }
    }

    /// The only change that was told since the last time.
    #[track_caller]
    fn told(&self) -> Changes {
        let mut told = std::mem::take(&mut *self.recorder.0.lock().unwrap());
        assert_eq!(told.len(), 1);
        told.remove(0)
    }

    fn told_nothing(&self) -> bool {
        self.recorder.0.lock().unwrap().is_empty()
    }
}

fn folders(of: &[Uuid]) -> Changes {
    Changes { folders: ids(of), ..Changes::default() }
}

fn entries(of: &[Uuid]) -> Changes {
    Changes { entries: ids(of), ..Changes::default() }
}

#[test]
fn a_change_tells_of_the_folders_and_entries_it_touched() {
    let test = Told::new();
    let library = &test.library;
    let mine = library.new_folder("Mine", None);
    assert_eq!(test.told(), folders(&[mine]));
    let other = library.new_folder("Other", None);
    assert_eq!(test.told(), folders(&[other]));
    library.move_folder(other, Some(mine)).unwrap();
    assert_eq!(test.told(), folders(&[other]));

    let one = library.new_entry(mine, "one two three");
    assert_eq!(test.told(), Changes { folders: ids(&[mine]), ..entries(&[one]) });
    let two = library.new_entry(mine, "two");
    test.told();
    library.edit_now(one, Some("Title"), None, false).unwrap();
    assert_eq!(test.told(), entries(&[one]));
    library.order_entries(mine, &[two, one]).unwrap();
    assert_eq!(test.told(), entries(&[one, two]));
    // Both folders have other contents now.
    library.move_entry(one, other).unwrap();
    assert_eq!(test.told(), Changes { folders: ids(&[mine, other]), ..entries(&[one]) });
    library.delete_entry(one).unwrap();
    assert_eq!(test.told(), Changes { folders: ids(&[other]), ..entries(&[one]) });

    library.delete_folder(mine, library.folder(mine).unwrap().members).unwrap();
    assert_eq!(test.told(), Changes { folders: ids(&[mine, other]), ..entries(&[two]) });
}

/// It is saved all the time, so it is told apart from everything else.
#[test]
fn a_place_is_told_apart_from_the_entry() {
    let test = Told::new();
    let library = &test.library;
    let entry = library.new_entry(library.new_folder("Mine", None), "one two three");
    let text = library.entry(entry).unwrap().text;
    let audio = NewAudio { file: library.staged("A"), origin: generated(), text: text.clone(), words: timings(1.0) };
    library.install_audio(entry, audio).unwrap();
    test.recorder.0.lock().unwrap().clear();

    let places = Changes { places: ids(&[entry]), ..Changes::default() };
    library.save_reading_place(entry, 4, &text).unwrap();
    assert_eq!(test.told(), places);
    library.listen(entry, 2.4, None).unwrap();
    assert_eq!(test.told(), places);
    // The place moves with the text here, and the entry is asked for anyway.
    library.edit_now(entry, None, Some("so one two three"), false).unwrap();
    assert_eq!(test.told(), entries(&[entry]));
}

#[test]
fn notes_are_told_of_by_their_entry() {
    let test = Told::new();
    let library = &test.library;
    let folder = library.new_folder("Mine", None);
    let entry = library.new_entry(folder, "one two three");
    let text = library.entry(entry).unwrap().text;
    test.recorder.0.lock().unwrap().clear();

    let notes = Changes { notes: ids(&[entry]), ..Changes::default() };
    let new = NewNote { entry, text, start_offset: 4, end_offset: 7, comment: "c".into() };
    let note = library.add_note(new.clone()).unwrap();
    assert_eq!(test.told(), notes);
    library.set_comment(note, TextChange { from: "c".into(), to: "d".into() }).unwrap();
    assert_eq!(test.told(), notes);
    library.delete_note(note).unwrap();
    assert_eq!(test.told(), notes);

    library.add_note(new).unwrap();
    test.told();
    // An edit moves the notes, and a deletion takes them along.
    library.edit_now(entry, None, Some("so one two three"), false).unwrap();
    assert_eq!(test.told(), Changes { notes: ids(&[entry]), ..entries(&[entry]) });
    library.delete_entry(entry).unwrap();
    assert_eq!(test.told(), Changes { folders: ids(&[folder]), notes: ids(&[entry]), ..entries(&[entry]) });
}

#[test]
fn a_record_that_is_stored_as_it_was_tells_nobody() {
    let test = Told::new();
    let library = &test.library;
    let folder = library.new_folder("Mine", None);
    let entry = library.new_entry(folder, "one two three");
    test.recorder.0.lock().unwrap().clear();
    library.change_record(folder, |_: &mut FolderRecord| ());
    library.change_record(entry, |_: &mut EntryRecord| ());
    assert!(test.told_nothing());

    // What an undone change touched is not told with the next one.
    let failed: Result<()> = library.change(|change| {
        change.execute("DELETE FROM folders", [])?;
        Err(Error::OtherText)
    });
    assert!(failed.is_err() && test.told_nothing());
    library.refuse_to_store(true);
    assert!(library.delete_entry(entry).is_err());
    library.refuse_to_store(false);
    library.set_finished(entry, true).unwrap();
    assert_eq!(test.told(), entries(&[entry]));

    // Entries that the store deletes with their folder are told of as well.
    library.change(|change| Ok(change.execute("DELETE FROM folders", [])?)).unwrap();
    assert_eq!(test.told(), Changes { folders: ids(&[folder]), ..entries(&[entry]) });
}

#[test]
fn all_that_a_change_dates_has_the_time_of_the_library() {
    let library = library();
    library.set_time(1_000);
    let folder = library.new_folder("Mine", None);
    let entry = library.new_entry(folder, "text");
    let book = library.import(None).unwrap().folder;
    library.set_time(5_000);
    library.edit_now(entry, Some("New"), None, false).unwrap();
    let (folder, record) = (library.folder_record(folder), library.entry_record(entry));
    assert_eq!((folder.created_at, folder.last_activity_at), (Time(1_000), Time(1_000)));
    assert_eq!(
        (record.created_at, record.updated_at, record.text_updated_at),
        (Time(1_000), Time(5_000), Some(Time(5_000)))
    );
    let book = library.folder_record(book);
    assert_eq!((book.created_at, book.speech.unwrap().at), (Time(1_000), Some(Time(1_000))));
    library.delete_entry(entry).unwrap();
    assert_eq!(library.tombstone(entry).unwrap().deleted_at, Time(5_000));
}
