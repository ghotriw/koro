//! What the next launch finds after the app was killed, or after the disk was full. The test runs itself again as another
//! process, which ends in the middle of a change.

use std::process::Command;

use super::*;

const ROOT: &str = "KORO_TEST_ROOT";
const WORK: &str = "KORO_TEST_WORK";

/// The process that is killed. It does nothing when it is run as a test.
#[test]
fn child() {
    let (Ok(root), Ok(work)) = (std::env::var(ROOT), std::env::var(WORK)) else { return };
    let root = PathBuf::from(root);
    let library = Library::open(&root.join("library")).unwrap();
    let folder = library.folders().unwrap().iter().find(|folder| folder.name == "Mine").map(|folder| folder.id);
    let result = match work.as_str() {
        "import" => library.import_book(request(root.join("book.epub"), None), &Importing).map(drop),
        "cover" => library.set_cover(folder.unwrap(), Some(b"new")),
        "audio" => {
            let entry = library.entries(folder.unwrap()).unwrap().remove(0);
            let words = timings(2.0);
            let file = root.join("new.m4a");
            library.install_audio(entry.id, NewAudio { file, origin: generated(), text: entry.text, words })
        }
        "job" => {
            let entry = library.entries(folder.unwrap()).unwrap().remove(0);
            let speech = Speech { voice: "phonon:Anna".into(), speed: 1.0 };
            library.generate_again(entry.id, speech, None, &|_| "1".into()).unwrap();
            let job = library.job(entry.id).unwrap().unwrap().id;
            let input = library.job_input(job, &|_| "1".into()).unwrap().unwrap();
            let file = library.place_to_make("made.m4a");
            std::fs::write(&file, "new").unwrap();
            let new = Made { file, words: timings(2.0) };
            // Not before: what was stored so far has a commit too.
            unsafe { std::env::set_var("KORO_DIE_AT", std::env::var("KORO_THEN_DIE_AT").unwrap()) };
            library.finish_job(&input, new, &|_| "1".into()).map(drop)
        }
        "choose" | "align" => {
            let entry = library.entries(folder.unwrap()).unwrap().remove(0);
            let format = RecordingFormat { tempo: 1.0, bit_rate: 64_000, is_stereo: false };
            let choose = || library.choose_file(entry.id, &root.join("new.m4a"), "new.m4a", format, None);
            let die = || unsafe { std::env::set_var("KORO_DIE_AT", std::env::var("KORO_THEN_DIE_AT").unwrap()) };
            if work == "choose" {
                die();
                choose()
            } else {
                choose().unwrap();
                library.align(&[entry.id], &[], &|_| "1".into()).unwrap();
                let job = library.job(entry.id).unwrap().unwrap().id;
                let input = library.job_input(job, &|_| "1".into()).unwrap().unwrap();
                let file = library.place_to_make("made.m4a");
                std::fs::write(&file, "new").unwrap();
                die();
                library.finish_job(&input, Made { file, words: timings(2.0) }, &|_| "1".into()).map(drop)
            }
        }
        "hold" => {
            println!("result: held");
            std::io::stdin().read_line(&mut String::new()).unwrap();
            Ok(())
        }
        "delete" => library.delete_folder(folder.unwrap(), library.folder(folder.unwrap()).unwrap().members),
        "import on a full disk" => {
            limit_files(200_000);
            let result = library.import_book(request(root.join("book.epub"), None), &Importing).map(drop);
            assert!(result.is_err());
            // The library goes on with what fits.
            library.new_folder("After", None);
            result
        }
        _ => unreachable!(),
    };
    println!("result: {result:?}");
}

/// Writing a file beyond this size fails, as on a full disk.
fn limit_files(bytes: u64) {
    let limit = libc::rlimit { rlim_cur: bytes, rlim_max: bytes };
    unsafe {
        libc::signal(libc::SIGXFSZ, libc::SIG_IGN);
        assert_eq!(libc::setrlimit(libc::RLIMIT_FSIZE, &limit), 0);
    }
}

/// A folder with an entry that has audio "old", and a cover "old".
fn prepare() -> (TempDir, Uuid, Uuid) {
    let root = tempfile::tempdir().unwrap();
    let library = Library::open(&root.path().join("library")).unwrap();
    let folder = library.new_folder("Mine", None);
    library.set_cover(folder, Some(b"old")).unwrap();
    let entry = library.new_entry(folder, "one two three");
    let file = root.path().join("old.m4a");
    std::fs::write(&file, "old").unwrap();
    std::fs::write(root.path().join("new.m4a"), "new").unwrap();
    let text = library.entry(entry).unwrap().text;
    library.install_audio(entry, NewAudio { file, origin: generated(), text, words: timings(1.0) }).unwrap();
    (root, folder, entry)
}

/// Does `work` in a process that dies at `place`, and opens the library again.
fn killed(root: &Path, work: &str, place: &str) -> Library {
    killed_with(root, work, ("KORO_DIE_AT", place))
}

fn killed_with(root: &Path, work: &str, (when, place): (&str, &str)) -> Library {
    let run = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "tests::crash::child", "--nocapture"])
        .envs([(ROOT, root.to_str().unwrap()), (WORK, work), (when, place)])
        .output()
        .unwrap();
    let output = String::from_utf8_lossy(&run.stdout);
    assert!(!run.status.success() && !output.contains("result:"), "{work} was not killed {place}: {output}");
    let library = Library::open(&root.join("library")).unwrap();
    let check: String =
        library.read(|store| Ok(store.query_row("PRAGMA integrity_check", [], |row| row.get(0))?)).unwrap();
    assert_eq!(check, "ok");
    library
}

const BEFORE: &str = "before the commit";
const AFTER: &str = "after the commit";

#[test]
fn an_import_that_was_killed_is_there_whole_or_not_at_all() {
    for (place, is_there) in [("book files written", false), (BEFORE, false), (AFTER, true)] {
        let (root, _, _) = prepare();
        epub(root.path());
        let library = killed(root.path(), "import", place);
        assert_eq!(library.names(None).contains(&"Test Book".into()), is_there, "{place}");
        // The cover and the audio of the folder; those of the book are its cover, source and image.
        assert_eq!(library.file_names().len(), if is_there { 5 } else { 2 }, "{place}");
        assert_eq!(library.count("entries"), if is_there { 4 } else { 1 }, "{place}");
        if let Some(book) = library.folders().unwrap().into_iter().find(|folder| folder.is_imported_book) {
            assert!(
                book.cover.unwrap().exists()
                    && library.open_book(book.id, OpeningPlace::Saved).unwrap().images.len() == 1
            );
        }
    }
}

#[test]
fn a_replaced_file_is_the_old_or_the_new_one_and_never_both() {
    for (place, expected) in [(BEFORE, "old"), (AFTER, "new")] {
        let (root, folder, entry) = prepare();
        let library = killed(root.path(), "cover", place);
        assert_eq!(std::fs::read_to_string(library.folder(folder).unwrap().cover.unwrap()).unwrap(), expected);
        assert_eq!(library.file_names().len(), 2, "{place}");

        drop(library);
        let library = killed(root.path(), "audio", place);
        let AudioState::Here(file) = library.entry(entry).unwrap().audio else { panic!("{place}") };
        assert_eq!(std::fs::read_to_string(file).unwrap(), expected);
        assert_eq!(library.words(entry).unwrap(), timings(if expected == "old" { 1.0 } else { 2.0 }));
        assert_eq!(library.file_names().len(), 2, "{place}");
    }
}

/// Else audio would be made twice, or never.
#[test]
fn a_job_ends_with_its_audio_or_not_at_all() {
    for (place, expected, jobs) in [(BEFORE, "old", 1), (AFTER, "new", 0)] {
        let (root, _, entry) = prepare();
        let library = killed_with(root.path(), "job", ("KORO_THEN_DIE_AT", place));
        let AudioState::Here(file) = library.entry(entry).unwrap().audio else { panic!("{place}") };
        assert_eq!(std::fs::read_to_string(file).unwrap(), expected);
        assert_eq!((library.jobs().unwrap().len(), library.file_names().len()), (jobs, 2), "{place}");
    }
}

#[test]
fn a_chosen_file_is_there_with_its_choice_and_goes_with_its_audio() {
    // The audio, the cover and the copy.
    for (work, place, expected, files) in [
        ("choose", BEFORE, "old", 2),
        ("choose", AFTER, "old", 3),
        ("align", BEFORE, "old", 3),
        ("align", AFTER, "new", 2),
    ] {
        let (root, _, entry) = prepare();
        let library = killed_with(root.path(), work, ("KORO_THEN_DIE_AT", place));
        let AudioState::Here(file) = library.entry(entry).unwrap().audio else { panic!("{place}") };
        assert_eq!(std::fs::read_to_string(file).unwrap(), expected);
        assert_eq!(library.track(entry).unwrap().unwrap().has_chosen_file, files == 3, "{work} {place}");
        assert_eq!(library.file_names().len(), files, "{work} {place}");
        // The file of the user is never touched.
        assert!(root.path().join("new.m4a").exists());
    }
}

#[test]
fn a_deletion_that_was_killed_happened_with_its_files_or_not_at_all() {
    for (place, is_there) in [(BEFORE, true), (AFTER, false)] {
        let (root, folder, _) = prepare();
        let library = killed(root.path(), "delete", place);
        assert_eq!(library.folder(folder).is_ok(), is_there);
        assert_eq!(library.file_names().len(), if is_there { 2 } else { 0 });
        assert_eq!(library.count("tombstones"), if is_there { 0 } else { 2 });
    }
}

#[test]
fn another_process_does_not_open_the_library_until_this_one_ends() {
    use std::io::BufRead;
    let (root, _, _) = prepare();
    let mut other = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "tests::crash::child", "--nocapture"])
        .envs([(ROOT, root.path().to_str().unwrap()), (WORK, "hold")])
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let output = std::io::BufReader::new(other.stdout.take().unwrap());
    assert!(output.lines().map_while(std::result::Result::ok).any(|line| line.contains("held")));
    let path = root.path().join("library");
    assert!(matches!(Library::open(&path), Err(Error::InUse)));
    other.kill().unwrap();
    other.wait().unwrap();
    assert!(Library::open(&path).is_ok());
}

#[test]
fn a_full_disk_fails_the_import_and_leaves_the_library_whole() {
    let (root, folder, entry) = prepare();
    // The archive is small, and its text does not fit into the store.
    epub_with(root.path(), &format!("<p>{}</p>", "word ".repeat(100_000)));
    let run = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "tests::crash::child", "--nocapture"])
        .envs([(ROOT, root.path().to_str().unwrap()), (WORK, "import on a full disk")])
        .output()
        .unwrap();
    let output = String::from_utf8_lossy(&run.stdout);
    assert!(run.status.success() && output.contains("result: Err"), "{output}{}", String::from_utf8_lossy(&run.stderr));
    let library = Library::open(&root.path().join("library")).unwrap();
    assert_eq!(library.names(None), ["After", "Mine"]);
    assert_eq!((library.count("entries"), library.file_names().len()), (1, 2));
    assert!(library.folder(folder).is_ok() && library.words(entry).unwrap().len() == 3);
}
