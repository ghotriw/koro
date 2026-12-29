//! A library in a folder, for checks without an app.

use std::ops::ControlFlow;
use std::path::Path;
use std::time::Instant;

use koro_library::*;
use koro_speech::{Align, Aligner};

use crate::Result;

/// Goes on to the end. A cover needs a system that can make its image small.
struct Silent;

impl ImportObserver for Silent {
    fn progress(&self, _: ImportStep, _: f64) -> bool {
        true
    }
    fn cover(&self, _: &Path) -> Option<Vec<u8>> {
        None
    }
}

pub fn list(folder: &Path) -> Result<()> {
    let started = Instant::now();
    let library = Library::open(folder)?;
    let folders = library.folders()?;
    println!("opened and read in {:.1} ms", milliseconds(started));
    for folder in folders {
        let started = Instant::now();
        let entries = library.entries(folder.id)?;
        let characters: u64 = entries.iter().map(|entry| u64::from(entry.text_length)).sum();
        let listed = milliseconds(started);
        let started = Instant::now();
        let blocks = library.open_book(folder.id, OpeningPlace::Saved)?.text.blocks.len();
        println!(
            "{}  {}: {} entries, {characters} characters, listed in {listed:.1} ms, {blocks} blocks read in {:.0} ms",
            folder.id,
            folder.name,
            entries.len(),
            milliseconds(started)
        );
    }
    Ok(())
}

pub fn add(folder: &Path, files: &[&str]) -> Result<()> {
    let library = Library::open(folder)?;
    let mut texts = library.folders()?.into_iter().find(|folder| folder.name == "Texts").map(|folder| folder.id);
    for file in files.iter().map(Path::new) {
        let started = Instant::now();
        let name = file.file_stem().unwrap_or_default().to_string_lossy().into_owned();
        if file.extension().is_some_and(|extension| extension.eq_ignore_ascii_case("epub")) {
            let request = ImportRequest { file: file.into(), file_name: None, parent: None, speech: None };
            match library.import_book(request, &Silent) {
                Ok(book) => {
                    println!("{}: {} chapters in {:.0} ms", book.title, book.chapter_count, milliseconds(started))
                }
                Err(error) => println!("{name}: {error}"),
            }
            continue;
        }
        // One that cannot be read leaves no folder behind.
        koro_book::decode_text(&std::fs::read(file)?)?;
        let folder = match texts {
            Some(folder) => folder,
            None => {
                let new =
                    FolderProperties { name: "Texts".into(), icon: "folder.fill".into(), continuous_playback: true };
                *texts.insert(library.add_folder(new, None, None)?)
            }
        };
        library.add_text_file(folder, file, &file.file_name().unwrap_or_default().to_string_lossy())?;
    }
    Ok(())
}

pub fn entries(folder: &Path, id: &str) -> Result<()> {
    for entry in Library::open(folder)?.entries(Uuid::parse_str(id)?)? {
        let audio = if let AudioState::Here(_) = entry.audio { "audio" } else { "-" };
        println!("{} {:>8} {audio:5} {}", entry.id, entry.text_length, entry.title);
    }
    Ok(())
}

/// Finds the words of the entry in the recording, and gives it a copy of the file as its audio.
pub fn align(folder: &Path, entry: &str, recording: &Path, model: &Path) -> Result<()> {
    let library = Library::open(folder)?;
    let entry = library.entry(Uuid::parse_str(entry)?)?;
    // On its own, an entry is one chapter that starts at 0.
    let text = library.open_entry(entry.id, OpeningPlace::Saved)?.text.text;
    let started = Instant::now();
    let found = Aligner::load(model)?.align(recording, &text, &[], &mut |_| ControlFlow::Continue(()))?;
    let count = found.len();
    let words: Vec<TimedWord> = found.into_iter().filter(|found| found.spoken).map(|found| found.word).collect();
    println!("{}: {} of {count} words in {:.1} s", entry.title, words.len(), started.elapsed().as_secs_f64());

    // The library takes the file it is given away.
    let name = recording.file_name().ok_or("the recording has no name")?;
    let copies = tempfile::tempdir()?;
    let file = copies.path().join(name);
    std::fs::copy(recording, &file)?;
    let origin = AudioOrigin::UserFile { name: name.to_string_lossy().into_owned() };
    library.install_audio(entry.id, NewAudio { file, origin, text: entry.text, words })?;
    Ok(())
}

fn milliseconds(since: Instant) -> f64 {
    since.elapsed().as_secs_f64() * 1000.0
}
