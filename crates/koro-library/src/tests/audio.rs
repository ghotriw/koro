use koro_book::markdown_document;

use super::*;
use crate::timings::carried;

fn with_audio(origin: AudioOrigin) -> (Fixture, Uuid) {
    let library = library();
    let entry = library.new_entry(library.new_folder("Mine", None), "alpha beta gamma");
    install(&library, entry, "A", origin);
    (library, entry)
}

fn install(library: &Fixture, entry: Uuid, contents: &str, origin: AudioOrigin) {
    let words = vec![word(0, 5, 0.0, 1.0), word(6, 10, 1.0, 2.0), word(11, 16, 2.0, 3.0)];
    let text = library.entry(entry).unwrap().text;
    library.install_audio(entry, NewAudio { file: library.staged(contents), origin, text, words }).unwrap();
}

fn file(library: &Fixture, entry: Uuid) -> PathBuf {
    match library.entry(entry).unwrap().audio {
        AudioState::Here(path) => path,
        state => panic!("{state:?}"),
    }
}

#[test]
fn new_audio_replaces_the_old_file_once_it_is_stored() {
    let (library, entry) = with_audio(generated());
    let first = file(&library, entry);
    assert_eq!(std::fs::read(&first).unwrap(), b"A");
    let before = library.entry_record(entry);
    assert_eq!((before.version, before.text_version), (1, 0));

    let staged = library.staged("B");
    let (text, words) = (library.entry(entry).unwrap().text, vec![word(0, 5, 0.0, 1.0)]);
    library.refuse_to_store(true);
    let new = NewAudio { file: staged.clone(), origin: generated(), text: text.clone(), words: words.clone() };
    assert!(library.install_audio(entry, new).is_err());
    // It can be the only copy of a recording.
    assert_eq!(std::fs::read(&staged).unwrap(), b"B");
    library.refuse_to_store(false);
    assert_eq!(library.entry_record(entry), before);
    assert_eq!((library.words(entry).unwrap().len(), library.file_names().len()), (3, 1));

    library.install_audio(entry, NewAudio { file: staged.clone(), origin: generated(), text, words }).unwrap();
    assert!(!staged.exists());
    let second = file(&library, entry);
    assert!(first != second && !first.exists());
    assert_eq!(library.entry(entry).unwrap().audio_size, Some(1));
    assert_eq!(library.entry_record(entry).audio.unwrap().hash, sha("B"));
}

/// JSON has no such numbers: they would be stored as nothing, and the library could not be read again.
#[test]
fn numbers_that_cannot_be_stored_are_refused() {
    let (library, entry) = with_audio(generated());
    let folder = library.entry(entry).unwrap().folder;
    let text = library.entry(entry).unwrap().text;
    let files = library.file_names();
    for number in [f64::NAN, f64::INFINITY, f64::MAX, -1.0] {
        let speech = Speech { voice: "aoede".into(), speed: number };
        assert!(matches!(library.set_speech(folder, speech.clone()), Err(Error::InvalidNumber)), "{number}");
        let import = ImportRequest { speech: Some(speech), ..request(epub(library.root.path()), None) };
        assert!(matches!(library.import_book(import, &Importing), Err(Error::InvalidNumber)));
        if number != f64::MAX {
            assert!(matches!(library.listen(entry, number, None), Err(Error::InvalidNumber)));
            let origin = AudioOrigin::Generated { voice: "a".into(), speed: number, model_version: "1".into() };
            let words = vec![word(0, 5, 0.0, 1.0)];
            let new = NewAudio { file: library.staged("B"), origin, text: text.clone(), words };
            assert!(matches!(library.install_audio(entry, new), Err(Error::InvalidNumber)));
        }
    }
    library.listen(entry, 1.0, Some(f64::NAN)).unwrap();
    assert!(library.folders().is_ok() && library.entry(entry).is_ok());
    assert_eq!(library.file_names(), files);
}

#[test]
fn audio_of_a_text_edited_meanwhile_or_of_a_deleted_entry_is_refused() {
    let (library, entry) = with_audio(generated());
    let (text, words) = (library.entry(entry).unwrap().text, vec![word(0, 5, 0.0, 1.0)]);
    library.edit_now(entry, None, Some("alpha"), false).unwrap();
    let new = || NewAudio { file: library.staged("B"), origin: generated(), text: text.clone(), words: words.clone() };
    assert!(matches!(library.install_audio(entry, new()), Err(Error::OtherText)));
    library.delete_entry(entry).unwrap();
    assert!(matches!(library.install_audio(entry, new()), Err(Error::EntryDeleted)));
    assert!(library.file_names().is_empty());
}

#[test]
fn generated_audio_goes_with_the_text_it_spoke_and_stays_with_formatting() {
    let (library, entry) = with_audio(generated());
    library.edit_now(entry, None, Some("alpha **beta** gamma"), false).unwrap();
    assert!(file(&library, entry).exists() && library.words(entry).unwrap().len() == 3);
    library.edit_now(entry, None, Some("alpha gamma"), false).unwrap();
    assert_eq!(library.entry(entry).unwrap().audio, AudioState::None);
    assert!(library.file_names().is_empty() && library.count("timings") == 0);
    assert!(library.entry_record(entry).deleted_recordings.is_empty());
}

#[test]
fn a_recording_stays_with_the_words_that_are_left() {
    let (library, entry) = with_audio(recording());
    library.listen(entry, 2.5, None).unwrap();
    library.edit_now(entry, None, Some("alpha delta gamma"), false).unwrap();
    assert!(file(&library, entry).exists());
    let words = library.words(entry).unwrap();
    assert_eq!(words, [word(0, 5, 0.0, 1.0), word(12, 17, 2.0, 3.0)]);
    // The seconds belong to the audio, not to the text.
    assert_eq!(library.start_time(entry).unwrap(), Some(2.5));
}

#[test]
fn a_recording_with_no_words_left_is_deleted_only_with_consent() {
    let (library, entry) = with_audio(recording());
    let before = library.entry_record(entry);
    let result = library.edit_now(entry, None, Some("nothing alike"), false);
    assert!(matches!(result, Err(Error::RecordingWouldBeLost { recording }) if recording == sha("A")));
    assert_eq!(library.entry_record(entry), before);
    assert!(library.markdown(entry).unwrap() == "alpha beta gamma" && file(&library, entry).exists());

    library.edit_now(entry, None, Some("nothing alike"), true).unwrap();
    assert_eq!(library.entry(entry).unwrap().audio, AudioState::None);
    assert_eq!(library.entry_record(entry).deleted_recordings.0, [sha("A")]);
    assert!(library.file_names().is_empty());
}

#[test]
fn a_replaced_recording_is_remembered_once_for_each_time() {
    let (library, entry) = with_audio(recording());
    install(&library, entry, "A", recording());
    install(&library, entry, "B", generated());
    install(&library, entry, "A", recording());
    install(&library, entry, "C", generated());
    assert_eq!(library.entry_record(entry).deleted_recordings.0, [sha("A"), sha("A")]);
}

#[test]
fn an_entry_whose_audio_was_removed_has_none() {
    let (library, entry) = with_audio(generated());
    let version = library.entry_record(entry).version;
    library.listen(entry, 0.4, None).unwrap();
    assert!(library.start_time(entry).unwrap().is_some());
    let agreed = library.agreed(&[entry]);
    assert_eq!(library.remove_all_audio(&[entry]), 1);
    let shown = library.entry(entry).unwrap();
    assert_eq!(
        (shown.audio, shown.audio_hash, shown.audio_size, shown.audio_origin),
        (AudioState::None, None, None, None)
    );
    let track = library.track(entry).unwrap().unwrap();
    assert!(track.is_spoken() && track.words.is_empty() && track.audio_hash.is_none());
    assert!(library.words(entry).unwrap().is_empty() && library.start_time(entry).unwrap().is_none());
    let record = library.entry_record(entry);
    assert!(library.file_names().is_empty() && record.audio.is_none() && library.count("timings") == 0);
    // The later record tells the other devices.
    assert!(record.version > version && record.deleted_recordings.is_empty());
    assert_eq!(library.remove_audio(&agreed, None).unwrap(), 0);
    install(&library, entry, "B", generated());
    assert!(file(&library, entry).exists() && library.words(entry).unwrap().len() == 3);
}

#[test]
fn a_removed_recording_is_forgotten_and_remembered_as_deleted() {
    let (library, entry) = with_audio(recording());
    let version = library.entry_record(entry).version;
    let hash = library.entry(entry).unwrap().audio_hash.unwrap();
    assert_eq!(library.remove_all_audio(&[entry]), 1);
    let record = library.entry_record(entry);
    assert!(record.audio.is_none() && library.file_names().is_empty());
    assert!(record.version > version && record.deleted_recordings.0 == [hash]);
}

#[test]
fn a_library_that_still_marks_removed_audio_opens_without_it() {
    let (Fixture { library, root }, entry) = with_audio(generated());
    drop(library);
    let sql = "ALTER TABLE entries ADD COLUMN audio_is_freed INTEGER NOT NULL DEFAULT 0;
        UPDATE entries SET audio_is_freed = 1, audio_file = NULL";
    rusqlite::Connection::open(root.path().join("library.sqlite")).unwrap().execute_batch(sql).unwrap();
    let library = Library::open(root.path()).unwrap();
    assert!(library.entry(entry).unwrap().audio == AudioState::None && library.words(entry).unwrap().is_empty());
    let folder = library.entry(entry).unwrap().folder;
    library.add_entry(folder, "New".into(), "text", None).unwrap();
}

/// Another window can have replaced it while the question was there, also by a recording with the same bytes.
#[test]
fn only_the_audio_the_user_was_asked_about_is_removed() {
    for (asked, name, origin) in [
        (generated(), "B", generated()),
        (recording(), "B", recording()),
        (generated(), "A", recording()),
        (recording(), "A", generated()),
    ] {
        let (library, entry) = with_audio(asked);
        let agreed = library.agreed(&[entry]);
        install(&library, entry, name, origin);
        assert_eq!(library.remove_audio(&agreed, None).unwrap(), 0);
        assert!(file(&library, entry).exists());
    }
}

#[test]
fn a_yes_for_one_entry_is_none_for_another() {
    let (library, one) = with_audio(generated());
    let other = library.new_entry(library.entry(one).unwrap().folder, "alpha beta gamma");
    install(&library, other, "B", generated());
    let agreed = library.agreed(&[one, other]);
    install(&library, one, "B", generated());
    assert_eq!(library.remove_audio(&agreed, None).unwrap(), 1);
    assert!(file(&library, one).exists() && library.entry(other).unwrap().audio == AudioState::None);
}

// Timings over an edit.

/// Every word of `old`, a second each, as it is found in `new`.
fn over(old: &str, new: &str) -> Vec<String> {
    let mut words = vec![];
    let mut offset = 0;
    for (index, text) in old.split(' ').enumerate() {
        let length = text.encode_utf16().count() as u32;
        words.push(word(offset, offset + length, index as f64, index as f64 + 1.0));
        offset += length + 1;
    }
    let units: Vec<u16> = new.encode_utf16().collect();
    let [old, new] = [old, new].map(|text| markdown_document(text).projection());
    let found = carried(&words, &old, &new);
    found.iter().map(|w| String::from_utf16(&units[w.start_offset as usize..w.end_offset as usize]).unwrap()).collect()
}

#[test]
fn words_that_stayed_keep_their_time() {
    assert_eq!(over("one two three", "one two three four"), ["one", "two", "three"]);
    // Both begin with "t".
    assert_eq!(over("one two three", "one three"), ["one", "three"]);
    assert_eq!(over("one two three", "a one 2 three"), ["one", "three"]);
    // Letters are compared, not words: the "o" is taken from "zero", and a word in two pieces has no time.
    assert_eq!(over("one two three", "zero one 2 three"), ["three"]);
    assert_eq!(over("📖 мир дом", "мир 📖 дом").len(), 2);
    assert_eq!(over("one two", "nothing alike"), Vec::<String>::new());
    assert_eq!(over("one two", ""), Vec::<String>::new());
}

#[test]
fn passages_are_found_again_after_a_large_edit() {
    let passage = |from: u32| (from..from + 60).map(|n| format!("word{n}")).collect::<Vec<_>>().join(" ");
    let (first, second) = (passage(1000), passage(5000));
    let new_part = (0..80).map(|n| format!("other{n}")).collect::<Vec<_>>().join(" ");
    let old = format!("{first} {second}");
    let found = over(&old, &format!("{new_part} {first} {new_part} {second} end"));
    assert!(found.len() >= 118, "{}", found.len());
    assert!(found.iter().all(|word| word.starts_with("word")));
    // The order stays, and no text is used twice.
    assert!(found.windows(2).all(|pair| pair[0] < pair[1]));
}

#[test]
fn replacing_a_recording_while_the_editor_asks_requires_fresh_consent() {
    let (library, entry) = with_audio(recording());
    let edit = |agreed| {
        let body = TextChange { from: "alpha beta gamma".into(), to: "nothing alike".into() };
        library.edit_entry(entry, None, Some(body), agreed)
    };
    let Err(Error::RecordingWouldBeLost { recording: first }) = edit(None) else { panic!() };
    install(&library, entry, "B", recording());
    let before = library.entry_record(entry);
    let Err(Error::RecordingWouldBeLost { recording: second }) = edit(Some(&first)) else { panic!() };
    assert_eq!(second, sha("B"));
    assert_eq!(library.entry_record(entry), before);
    assert!(file(&library, entry).exists());
    edit(Some(&second)).unwrap();
    assert_eq!(library.entry(entry).unwrap().audio, AudioState::None);
}
