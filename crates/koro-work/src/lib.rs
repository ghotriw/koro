//! The work of Koro that takes long: the models that speak and align, and the jobs that make audio (docs/phase-4.md).
//! It starts no thread, and every call blocks the one it is made on.

mod engine;
mod fit;
mod models;
mod pack;
#[cfg(test)]
mod tests;
mod voices;
mod work;

pub use engine::SpeechEngine;
pub use models::{Download, ModelError, ModelState, Models};
pub use pack::{Pack, PackFile};
pub use voices::{Voice, voices};
pub use work::{Conversion, Converter, Encoder, JobState, Tools, Work};
