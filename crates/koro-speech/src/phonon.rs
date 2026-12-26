use std::ffi::{CStr, CString, c_char, c_void};
use std::path::Path;

use ptts_ffi::*;

use crate::words::{Utf16, WordPlaces};
use crate::{Error, Flow, TimedWord};

/// Samples in a second of Phonon's sound.
pub const SAMPLE_RATE: u32 = 24_000;

/// What Phonon gives while it speaks, in order.
#[derive(Debug, Clone, PartialEq)]
pub enum Speech<'a> {
    /// Sound right after the one before it, mono.
    Sound(&'a [f32]),
    /// All sound of the text up to `end`, a UTF-16 offset, is given. Speech can stop here and go on from `end` in another
    /// call. The times count from the start of the call.
    Group { end: u32, words: Vec<TimedWord> },
}

/// Phonon, on Core ML on Apple systems and on the CPU elsewhere. The C interface is the one that offers both.
pub struct Phonon(*mut PttsHandle);

// The handle belongs to this value alone, and every use of it takes `&mut self`.
unsafe impl Send for Phonon {}

impl Phonon {
    /// Loads the model in the folder `model`: a Core ML bundle on Apple systems, a checkpoint elsewhere.
    pub fn load(model: &Path) -> Result<Self, Error> {
        let unit = if cfg!(target_vendor = "apple") { PTTS_UNIT_ANE } else { PTTS_UNIT_CPU };
        let phonon = Self(unsafe { ptts_new(string(&model.to_string_lossy()).as_ptr(), unit, c"en".as_ptr()) });
        if phonon.0.is_null() { Err(phonon.failure()) } else { Ok(phonon) }
    }

    /// Chooses a voice for the next calls.
    pub fn set_voice(&mut self, voice: &str) -> Result<(), Error> {
        let done = unsafe { ptts_set_voice(self.0, string(voice).as_ptr()) };
        if done { Ok(()) } else { Err(self.failure()) }
    }

    /// Chooses the speed for the next calls: 0 is the model's own, less is faster, from -0.4 to 0.4.
    pub fn set_duration_delta(&mut self, value: f32) -> Result<(), Error> {
        let done = unsafe { ptts_set_duration_delta(self.0, value) };
        if done { Ok(()) } else { Err(self.failure()) }
    }

    /// Speaks `text` until its end or until `give` breaks.
    pub fn speak(&mut self, text: &str, give: impl FnMut(Speech) -> Flow) -> Result<(), Error> {
        let mut call = Call { give, places: WordPlaces::new(text), utf16: Utf16::new(text), words: Vec::new() };
        let mut result = PttsResult { frames: 0, samples: 0, ttfa_ms: 0.0, total_ms: 0.0 };
        let (sound, word, group) = callbacks(&call);
        let user = (&raw mut call).cast();
        // A zero byte would end the text early. A space is as long, so the offsets stay.
        let text = string(text);
        let done =
            unsafe { ptts_speak_with_groups(self.0, text.as_ptr(), sound, word, Some(group), user, &raw mut result) };
        if done { Ok(()) } else { Err(self.failure()) }
    }

    fn failure(&self) -> Error {
        let message = unsafe { ptts_last_error(self.0) };
        let message = if message.is_null() { c"unknown" } else { unsafe { CStr::from_ptr(message) } };
        Error::Phonon(message.to_string_lossy().into_owned())
    }
}

impl Drop for Phonon {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { ptts_free(self.0) }
        }
    }
}

/// What the callbacks of one call share.
struct Call<'a, G> {
    give: G,
    places: WordPlaces<'a>,
    utf16: Utf16<'a>,
    /// The words of the group that is being spoken, as the engine tells of them.
    words: Vec<(String, f64, f64)>,
}

type Callbacks = (PttsFrameFn, PttsWordTimestampFn, extern "C" fn(usize, usize, *mut c_void) -> bool);

/// The callbacks for a call of this type; `_call` only names it.
fn callbacks<G: FnMut(Speech) -> Flow>(_call: &Call<G>) -> Callbacks {
    (sound::<G>, word::<G>, group::<G>)
}

extern "C" fn sound<G: FnMut(Speech) -> Flow>(samples: *const f32, count: usize, call: *mut c_void) -> bool {
    let call = unsafe { &mut *call.cast::<Call<G>>() };
    (call.give)(Speech::Sound(unsafe { std::slice::from_raw_parts(samples, count) })).is_continue()
}

extern "C" fn word<G>(text: *const c_char, start: f64, end: f64, call: *mut c_void) {
    let call = unsafe { &mut *call.cast::<Call<G>>() };
    call.words.push((unsafe { CStr::from_ptr(text) }.to_string_lossy().into_owned(), start, end));
}

extern "C" fn group<G: FnMut(Speech) -> Flow>(_start: usize, end: usize, call: *mut c_void) -> bool {
    let call = unsafe { &mut *call.cast::<Call<G>>() };
    let words = std::mem::take(&mut call.words)
        .into_iter()
        .filter_map(|(word, start, end_time)| {
            let place = call.places.find(&word, end)?;
            Some(TimedWord { start_offset: place.start, end_offset: place.end, start, end: end_time })
        })
        .collect();
    (call.give)(Speech::Group { end: call.utf16.offset(end), words }).is_continue()
}

fn string(text: &str) -> CString {
    CString::new(text.replace('\0', " ")).expect("the zeros are replaced")
}
