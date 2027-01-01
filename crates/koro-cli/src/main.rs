//! `koro-cli import FILE` shows what an import makes of a book or a text. With `--dump` it writes everything in lines, to
//! be compared with those of `tools/swift-import`.
//!
//! `koro-cli library FOLDER` lists the library in a folder, and `koro-cli library FOLDER add FILE...` puts books and texts
//! into it. `entries ID` lists what is in one of its folders, and `align ENTRY RECORDING MODEL` finds the words of an entry
//! in a recording and gives it that as its audio, to listen to in an app: MODEL is that of speech-align, compiled for Core
//! ML on a Mac. Not for the library of an app that is running.
//!
//! `koro-cli sync LIBRARY FOLDER` shares it with the others that were synced through FOLDER. `--no-audio` leaves audio out.

mod dump;
mod library;
mod sync;

use std::ops::ControlFlow;
use std::path::Path;
use std::process::ExitCode;

use koro_book::*;

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

fn main() -> ExitCode {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let arguments: Vec<&str> = arguments.iter().map(String::as_str).collect();
    let done = match arguments[..] {
        ["import", file] => import(Path::new(file), false),
        ["import", "--dump", file] => import(Path::new(file), true),
        ["library", folder] => library::list(Path::new(folder)),
        ["library", folder, "add", ref files @ ..] => library::add(Path::new(folder), files),
        ["library", folder, "entries", id] => library::entries(Path::new(folder), id),
        ["library", folder, "align", entry, recording, model] => {
            library::align(Path::new(folder), entry, Path::new(recording), Path::new(model))
        }
        ["sync", library, folder] => sync::sync(Path::new(library), Path::new(folder), true),
        ["sync", "--no-audio", library, folder] => sync::sync(Path::new(library), Path::new(folder), false),
        _ => {
            eprintln!(
                "usage: koro-cli import [--dump] FILE\n       koro-cli library FOLDER [add FILE... | entries ID | align ENTRY RECORDING MODEL]\n       koro-cli sync [--no-audio] LIBRARY FOLDER"
            );
            return ExitCode::from(2);
        }
    };
    match done {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("error: {error}");
            ExitCode::FAILURE
        }
    }
}

fn import(file: &Path, dump: bool) -> Result<()> {
    if !file.extension().is_some_and(|extension| extension.eq_ignore_ascii_case("epub")) {
        return import_text(file, dump);
    }
    let started = std::time::Instant::now();
    let imported = import_epub(file, ImportOptions::default(), &mut |_| ControlFlow::Continue(()))?;
    if dump {
        dump::book(&imported);
        return Ok(());
    }
    let ImportedBook { book, report, .. } = imported;
    println!("{} ({})", book.metadata.title, book.metadata.language.as_deref().unwrap_or("no language"));
    for credit in &book.metadata.credits {
        println!("  {}: {}", credit.role, credit.name);
    }
    println!("  {} resources, imported in {:.2} s\n", book.resources.len(), started.elapsed().as_secs_f64());
    for (chapter, facts) in book.chapters.iter().zip(&report.chapters) {
        println!(
            "{:8} {:>8} characters {:>4} notes  {}  {}",
            chapter.id,
            facts.text_length,
            facts.note_count,
            &chapter.document.projection().text_hash()[..12],
            chapter.title.as_deref().unwrap_or("(no title)")
        );
    }
    println!();
    for issue in &report.issues {
        let path = issue.path.as_deref().unwrap_or("-");
        println!("{:?} {:?} in {path}: {} (x{})", issue.severity, issue.kind, issue.detail, issue.count);
    }
    for issue in book.issues() {
        println!("BROKEN {issue:?}");
    }
    Ok(())
}

fn import_text(file: &Path, dump: bool) -> Result<()> {
    let transcript = Transcript::parse(&decode_text(&std::fs::read(file)?)?)?;
    if dump {
        dump::document(&transcript.document);
        return Ok(());
    }
    let projection = transcript.document.projection();
    println!("title: {}", transcript.title.as_deref().unwrap_or("(none)"));
    println!("skip: {} s, ignore: {:?}", transcript.skip_seconds, transcript.ignore_ranges);
    println!("text: {} characters, {}", projection.length(), projection.text_hash());
    println!("unspoken: {:?}\n", transcript.unspoken);
    println!("{}", projection.text());
    Ok(())
}
