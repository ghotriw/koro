use std::ffi::{CStr, CString, c_char, c_void};
use std::path::Path;

use ptts_ffi::*;

use crate::words::{Said, WordPlaces};
use crate::{Error, Flow, Speaker, Speech};

/// Samples in a second of Phonon's sound.
pub const SAMPLE_RATE: u32 = 24_000;

/// The names of its voices begin with this.
const VOICES: &str = "phonon:";

/// The speeds Phonon can speak at, and the `duration_delta` of each. The model takes no factor, and past 0.4 its effect levels off, so
/// these were measured (40m-en on the CPU, 7 texts).
const SPEEDS: [(f64, f32); 8] =
    [(0.87, 0.4), (0.91, 0.2), (0.94, 0.1), (1.0, 0.0), (1.09, -0.1), (1.16, -0.2), (1.2, -0.3), (1.26, -0.4)];

/// What computes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unit {
    /// With the CPU for what it cannot do. It takes half the time of the CPU, but iOS can refuse it to an app in the background.
    NeuralEngine,
    Cpu,
}

/// Those of this system, the best one first. All take the same model.
pub const UNITS: &[Unit] = if cfg!(target_vendor = "apple") { &[Unit::NeuralEngine, Unit::Cpu] } else { &[Unit::Cpu] };

/// Phonon, on Core ML on Apple systems and on the CPU elsewhere. The C interface is the one that offers both.
pub struct Phonon {
    handle: *mut PttsHandle,
    /// The one it has. To set it again would make it listen to the voice again.
    voice: Option<String>,
    /// The one it has. The CPU engine listens to the voice again after each time it is set.
    duration_delta: f32,
}

// The handle belongs to this value alone, and every use of it takes `&mut self`.
unsafe impl Send for Phonon {}

impl Phonon {
    /// Loads the model in the folder `model`: a Core ML bundle on Apple systems, a checkpoint elsewhere.
    pub fn load(model: &Path, unit: Unit) -> Result<Self, Error> {
        let unit = match unit {
            Unit::NeuralEngine => PTTS_UNIT_ANE,
            Unit::Cpu => PTTS_UNIT_CPU,
        };
        let handle = unsafe { ptts_new(string(&model.to_string_lossy()).as_ptr(), unit, c"en".as_ptr()) };
        let phonon = Self { handle, voice: None, duration_delta: 0.0 };
        if handle.is_null() { Err(phonon.failure()) } else { Ok(phonon) }
    }

    /// Chooses a voice for the next calls.
    fn set_voice(&mut self, voice: &str) -> Result<(), Error> {
        if self.voice.as_deref() == Some(voice) {
            return Ok(());
        }
        self.voice = None;
        if !unsafe { ptts_set_voice(self.handle, string(voice).as_ptr()) } {
            return Err(self.failure());
        }
        self.voice = Some(voice.into());
        Ok(())
    }

    /// Chooses the speed for the next calls: 0 is the model's own, less is faster, from -0.4 to 0.4.
    fn set_duration_delta(&mut self, value: f32) -> Result<(), Error> {
        if self.duration_delta == value {
            return Ok(());
        }
        if !unsafe { ptts_set_duration_delta(self.handle, value) } {
            return Err(self.failure());
        }
        self.duration_delta = value;
        Ok(())
    }

    /// Speaks `text` with the voice and the speed that were set, until its end or until `give` breaks.
    fn say(&mut self, text: &str, give: impl FnMut(Speech) -> Flow) -> Result<(), Error> {
        let mut call =
            Call { give, places: WordPlaces::new(text), words: Vec::new(), samples: 0, start: 0.0, is_broken: false };
        let mut result = PttsResult { frames: 0, samples: 0, ttfa_ms: 0.0, total_ms: 0.0 };
        let (sound, word, group) = callbacks(&call);
        let user = (&raw mut call).cast();
        // A zero byte would end the text early. A space is as long, so the offsets stay.
        let text = string(text);
        let done = unsafe {
            ptts_speak_with_groups(self.handle, text.as_ptr(), sound, word, Some(group), user, &raw mut result)
        };
        match done {
            true if call.is_broken => Err(Error::Phonon("the end of a group is not in the text".into())),
            true => Ok(()),
            false => Err(self.failure()),
        }
    }

    fn failure(&self) -> Error {
        let message = unsafe { ptts_last_error(self.handle) };
        let message = if message.is_null() { c"unknown" } else { unsafe { CStr::from_ptr(message) } };
        Error::Phonon(message.to_string_lossy().into_owned())
    }
}

impl Speaker for Phonon {
    fn speak(
        &mut self,
        text: &str,
        voice: &str,
        speed: f64,
        give: &mut dyn FnMut(Speech) -> Flow,
    ) -> Result<(), Error> {
        let name = voice.strip_prefix(VOICES).ok_or_else(|| Error::Voice(voice.into()))?;
        self.set_voice(name)?;
        self.set_duration_delta(duration_delta(speed))?;
        self.say(text, give)
    }
}

/// The speeds the engine of `voice` can speak at, the slowest first.
pub fn speeds(voice: &str) -> Vec<f64> {
    if voice.starts_with(VOICES) { SPEEDS.iter().map(|(speed, _)| *speed).collect() } else { vec![1.0] }
}

/// Of the speed nearest to `speed`.
fn duration_delta(speed: f64) -> f32 {
    let nearest = SPEEDS.iter().min_by(|a, b| (a.0 - speed).abs().total_cmp(&(b.0 - speed).abs()));
    nearest.map_or(0.0, |(_, delta)| *delta)
}

impl Drop for Phonon {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe { ptts_free(self.handle) }
        }
    }
}

/// What the callbacks of one call share.
struct Call<'a, G> {
    give: G,
    places: WordPlaces<'a>,
    /// The words of the group that is being spoken, as the engine tells of them.
    words: Vec<Said>,
    /// All that were given.
    samples: usize,
    /// When the group began.
    start: f64,
    is_broken: bool,
}

type Callbacks = (PttsFrameFn, PttsWordTimestampFn, extern "C" fn(usize, usize, *mut c_void) -> bool);

/// The callbacks for a call of this type; `_call` only names it.
fn callbacks<G: FnMut(Speech) -> Flow>(_call: &Call<G>) -> Callbacks {
    (sound::<G>, word::<G>, group::<G>)
}

extern "C" fn sound<G: FnMut(Speech) -> Flow>(samples: *const f32, count: usize, call: *mut c_void) -> bool {
    let call = unsafe { &mut *call.cast::<Call<G>>() };
    call.samples += count;
    (call.give)(Speech::Sound(unsafe { std::slice::from_raw_parts(samples, count) })).is_continue()
}

extern "C" fn word<G>(text: *const c_char, start: f64, end: f64, call: *mut c_void) {
    let call = unsafe { &mut *call.cast::<Call<G>>() };
    call.words.push((unsafe { CStr::from_ptr(text) }.to_string_lossy().into_owned(), start, end));
}

extern "C" fn group<G: FnMut(Speech) -> Flow>(_start: usize, end: usize, call: *mut c_void) -> bool {
    let call = unsafe { &mut *call.cast::<Call<G>>() };
    let words = std::mem::take(&mut call.words);
    let stop = call.samples as f64 / f64::from(SAMPLE_RATE);
    let start = std::mem::replace(&mut call.start, stop);
    let Some((words, end)) = call.places.group(end, &words, start, stop) else {
        call.is_broken = true;
        return false;
    };
    (call.give)(Speech::Group { end, words }).is_continue()
}

fn string(text: &str) -> CString {
    CString::new(text.replace('\0', " ")).expect("the zeros are replaced")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_speed_is_the_nearest_one_the_model_has() {
        assert_eq!([1.0, 0.5, 0.93, 1.1, 3.0].map(duration_delta), [0.0, 0.4, 0.1, -0.1, -0.4]);
    }
}
