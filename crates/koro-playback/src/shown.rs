//! What the mini player, the readers and the lock screen show. They work out nothing themselves.

use koro_book::TextIdentity;
use koro_library::Uuid;

use crate::{Direction, Place, ReaderId, Source};

#[derive(Debug, Clone, PartialEq, Default)]
pub struct Shown {
    pub state: State,
    /// What the player holds; none when it is idle.
    pub entry: Option<Uuid>,
    pub title: String,
    pub folder: Option<Uuid>,
    /// The folder is a book, and the entry a chapter.
    pub in_book: bool,
    /// The user wants it to play: the button is Pause, also while it loads or waits.
    pub is_wanted: bool,
    /// It was never played, only opened: no mini player.
    pub is_preview: bool,
    /// The lock screen and the headphones have it: from the first Play on, until the player lets it go or fails. One that a launch
    /// brought back waits for its Play.
    pub is_offered: bool,
    pub seconds: f64,
    pub duration: Option<f64>,
    /// Of the entry, 0 to 1.
    pub share: f64,
    pub rate: f64,
    /// The word that is spoken, or where the sound rests.
    pub word: Option<SpokenWord>,
    /// To seconds: speech has only a text to move in.
    pub can_seek: bool,
    pub can_skip: bool,
    pub can_go_next: bool,
    pub can_go_previous: bool,
    pub question: Option<Question>,
    /// The title of an entry that was passed over, since its audio could not be played.
    pub skipped: Option<String>,
    pub readers: Vec<ShownReader>,
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum State {
    #[default]
    Idle,
    /// It plays once it is loaded.
    Preparing,
    Playing,
    Paused,
    Waiting(Waiting),
    /// The entry ended, and nothing follows.
    Finished,
    Failed(Failure),
}

/// What an entry without audio here waits for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Waiting {
    /// Nothing: there is no text to speak, such as in a chapter that is a picture.
    NoText,
    /// The model that speaks its voice.
    Model,
    /// The recording the user chose for it was not aligned yet.
    File,
    /// Another device has it.
    Missing,
    /// The user freed its space.
    Freed,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Failure {
    /// There is no audio, or its file is gone.
    NoAudio,
    Unplayable,
    /// The library could not be read, and why.
    Library(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SpokenWord {
    pub entry: Uuid,
    pub start: u32,
    pub end: u32,
    pub text: TextIdentity,
}

/// Whether to leave a chapter the user is in: the other one opens at its beginning.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Question {
    pub direction: Direction,
    /// Where it is asked.
    pub from: Source,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ShownReader {
    pub reader: ReaderId,
    /// The text goes with the spoken word, and with the entry when another one plays.
    pub follows: bool,
    /// It shows where a link led: the text stays there.
    pub is_away: bool,
    /// What its bar controls.
    pub entry: Uuid,
    /// The bar controls the sound, so its buttons are those of the sound.
    pub controls_sound: bool,
    /// The bar controls the sound, and the user wants that to play: the button is Pause.
    pub is_wanted: bool,
    /// There is audio to skip in and to show seconds of. Else the bar moves in the text.
    pub has_audio: bool,
    pub can_skip: bool,
    pub can_go_next: bool,
    pub can_go_previous: bool,
    pub seconds: f64,
    /// By the words of the audio, while that is not loaded.
    pub duration: Option<f64>,
    pub share: f64,
    /// Where the text goes with the sound: the spoken word, the last one in a silence, and one character where nothing was
    /// spoken yet. None when it stays.
    pub along: Option<SpokenWord>,
    /// Where the text has to go, when its number is another one than before.
    pub go: Option<Go>,
}

/// The paused sound was moved, by a button or from another device, or the slider of a text without audio.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Go {
    pub number: u64,
    pub place: Place,
}
