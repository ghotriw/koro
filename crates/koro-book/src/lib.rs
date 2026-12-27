//! Books: import, chapter documents and the text they give. It writes no file but the ones it is told to.

mod book;
mod codec;
mod document;
mod epub;
mod markdown;
mod projection;
mod report;
mod stack;
#[cfg(test)]
mod tests;
mod timed_word;
mod transcript;

pub use book::*;
pub use codec::{DocumentError, SCHEMA_VERSION};
pub use document::*;
pub use epub::{BookArchive, IMPORTER_VERSION, ImportOptions, ImportedBook, hash_of_file, import_epub};
pub use markdown::markdown_document;
pub use projection::*;
pub use report::*;
pub use stack::with_stack;
pub use timed_word::TimedWord;
pub use transcript::{TimeRange, Transcript, TranscriptError, decode_text, header_title, text_document};
