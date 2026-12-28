//! Where speech can begin in a text. Offsets are in UTF-16 units.

use unicode_segmentation::UnicodeSegmentation;

/// A period after these ends no sentence.
const SHORT: [&str; 22] = [
    "Mr", "Mrs", "Ms", "Mx", "Dr", "Prof", "St", "Sr", "Jr", "Rev", "Hon", "Gen", "Col", "Capt", "Cmdr", "Lt", "Sgt",
    "Gov", "Sen", "Rep", "Messrs", "vs",
];

/// The start of the sentence that `offset` is in. The end of the text is the end.
pub fn sentence_start(text: &str, offset: u32) -> u32 {
    let at = byte(text, offset);
    if at == text.len() {
        return units(text);
    }
    // A sentence ends with its paragraph.
    let paragraph = text[..at]
        .rfind(['\n', '\u{2028}', '\u{2029}'])
        .map_or(0, |end| end + text[end..].chars().next().map_or(0, char::len_utf8));
    let mut start = paragraph;
    let mut before = "";
    for (begins, sentence) in text[paragraph..].split_sentence_bound_indices() {
        let begins = paragraph + begins;
        if begins > at {
            break;
        }
        if !goes_on(before) {
            start = begins;
        }
        before = sentence;
    }
    units(&text[..start])
}

/// Whether the sentence was cut after a title or an initial, as in `Mr. Smith` and `J. R. R. Tolkien`.
fn goes_on(sentence: &str) -> bool {
    let sentence = sentence.trim_end();
    let Some(word) = sentence.strip_suffix('.').and_then(|rest| rest.split_whitespace().next_back()) else {
        return false;
    };
    let word = word.trim_start_matches(|character: char| !character.is_alphanumeric());
    // `I.` ends one more often than it is a name.
    let is_initial = word != "I"
        && word.split('.').all(|part| {
            let mut letters = part.chars();
            letters.next().is_some_and(char::is_uppercase) && letters.next().is_none()
        });
    is_initial || SHORT.contains(&word)
}

/// The word at `offset`, else the next one, else the last one. The start of the text stays the start.
pub fn word_at(text: &str, offset: u32) -> (u32, u32) {
    if offset == 0 {
        return (0, 0);
    }
    let at = byte(text, offset);
    // A word has no line break inside, so the text before this line says nothing.
    let line = text[..at].rfind('\n').map_or(0, |end| end + 1);
    let mut next = words(&text[line..]).map(|(start, end)| (line + start, line + end));
    let next = next.find(|(_, end)| *end > at);
    let word = next.or_else(|| words(&text[..at]).next_back());
    word.map_or((0, 0), |(start, end)| (units(&text[..start]), units(&text[..end])))
}

/// Where the words start and end. For Unicode an underscore is a part of a word; here, as in the times of speech, `_this_` starts
/// with its first letter.
fn words(text: &str) -> impl DoubleEndedIterator<Item = (usize, usize)> {
    text.unicode_word_indices().filter_map(|(at, word)| Some((at + word.find(char::is_alphanumeric)?, at + word.len())))
}

/// The text from `offset` on.
pub fn text_from(text: &str, offset: u32) -> &str {
    &text[byte(text, offset)..]
}

/// Where the offset is in the text, or the start of the character it is inside of.
fn byte(text: &str, offset: u32) -> usize {
    let mut units = 0;
    let after = text.char_indices().find(|(_, character)| {
        units += character.len_utf16() as u32;
        units > offset
    });
    after.map_or(text.len(), |(at, _)| at)
}

pub fn units(text: &str) -> u32 {
    text.encode_utf16().count() as u32
}
