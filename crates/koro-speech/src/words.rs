use std::ops::Range;

use koro_book::TimedWord;
use unicode_categories::UnicodeCategories;
use unicode_segmentation::UnicodeSegmentation;

/// A word as the engine tells of it, with its start and end in seconds.
pub(crate) type Said = (String, f64, f64);

/// Finds spoken words in the text they come from, one group after another.
pub(crate) struct WordPlaces<'a> {
    text: &'a str,
    /// Where the next group begins, in bytes.
    next: usize,
    utf16: Utf16<'a>,
    /// For the early words, which are always ahead of the others.
    early: Utf16<'a>,
}

impl<'a> WordPlaces<'a> {
    pub fn new(text: &'a str) -> Self {
        Self { text, next: 0, utf16: Utf16::new(text), early: Utf16::new(text) }
    }

    /// The word at these bytes, which the engine tells of before its group ends.
    pub fn early(&mut self, bytes: Range<usize>, start: f64, end: f64) -> Option<TimedWord> {
        self.text.get(bytes.clone()).filter(|word| !word.is_empty())?;
        let range = without_punctuation(self.text, bytes);
        let (start_offset, end_offset) = (self.early.offset(range.start), self.early.offset(range.end));
        Some(TimedWord { start_offset, end_offset, start, end })
    }

    /// The words of the group that ends at the byte `end` and sounds from `start` to `stop`, and its end in UTF-16 units. The
    /// text between two words that the engine told of gets the time between them. A group without any such word gets none:
    /// there is nothing to go by. None when the group ends inside a character or before it begins.
    pub fn group(&mut self, end: usize, said: &[Said], start: f64, stop: f64) -> Option<(Vec<TimedWord>, u32)> {
        let group = self.text.get(self.next..end)?;
        let from = std::mem::replace(&mut self.next, end);
        let mut found: Vec<(Range<usize>, f64, f64)> = Vec::new();
        let (mut cursor, mut last) = (0, start);
        for (word, begins, ends) in said {
            let Some(at) = find(group, cursor, word) else { continue };
            cursor = at + word.len();
            // Never back, and never beyond the sound.
            let begins = begins.max(last).min(stop);
            last = ends.max(begins).min(stop);
            found.push((without_punctuation(group, at..cursor), begins, last));
        }
        let words = if found.is_empty() { found } else { with_untimed(group, found, start, stop) };
        let words = words
            .into_iter()
            .map(|(range, start, end)| TimedWord {
                start_offset: self.utf16.offset(from + range.start),
                end_offset: self.utf16.offset(from + range.end),
                start,
                end,
            })
            .collect();
        Some((words, self.utf16.offset(end)))
    }
}

/// Where the whole word is, from the byte `from` on.
fn find(text: &str, from: usize, word: &str) -> Option<usize> {
    if word.is_empty() {
        return None;
    }
    let joins = |character: Option<char>| character.is_some_and(char::is_alphanumeric);
    text[from..].match_indices(word).map(|(at, _)| from + at).find(|at| {
        // A word can begin or end with a mark that touches the next one: `Hello!World`.
        let before = joins(text[..*at].chars().next_back()) && joins(word.chars().next());
        let after = joins(text[at + word.len()..].chars().next()) && joins(word.chars().next_back());
        !before && !after
    })
}

/// The engine gives a word with the marks that touch it (`worry.”`). Marks alone stay as they are.
fn without_punctuation(text: &str, range: Range<usize>) -> Range<usize> {
    let word = &text[range.clone()];
    let rest = word.trim_start_matches(|character: char| character.is_punctuation());
    let start = range.end - rest.len();
    let rest = rest.trim_end_matches(|character: char| character.is_punctuation());
    if rest.is_empty() { range } else { start..start + rest.len() }
}

/// Words that were told no time for share the gap between their neighbours, by their length.
fn with_untimed(
    text: &str,
    found: Vec<(Range<usize>, f64, f64)>,
    start: f64,
    stop: f64,
) -> Vec<(Range<usize>, f64, f64)> {
    let all = text.unicode_word_indices().map(|(at, word)| without_punctuation(text, at..at + word.len()));
    // Underscores alone are a word for Unicode.
    let mut all = all.filter(|range| text[range.clone()].contains(char::is_alphanumeric)).peekable();
    let mut result: Vec<(Range<usize>, f64, f64)> = Vec::new();
    let mut untimed = Vec::new();
    let share = |result: &mut Vec<_>, untimed: &mut Vec<Range<usize>>, until: f64| {
        let from = result.last().map_or(start, |(_, _, end)| *end);
        let gap = (until - from).max(0.0);
        let length = |range: &Range<usize>| text[range.clone()].encode_utf16().count() as f64;
        let total: f64 = untimed.iter().map(length).sum();
        let mut done = 0.0;
        for range in untimed.drain(..) {
            let begins = from + gap * done / total;
            done += length(&range);
            result.push((range, begins, from + gap * done / total));
        }
    };
    for word in found {
        while let Some(range) = all.next_if(|range| range.start < word.0.end) {
            if range.end <= word.0.start {
                untimed.push(range);
            }
        }
        share(&mut result, &mut untimed, word.1);
        result.push(word);
    }
    untimed.extend(all);
    share(&mut result, &mut untimed, stop);
    result
}

/// Turns byte offsets into UTF-16 offsets, reading the text once when the offsets grow.
pub(crate) struct Utf16<'a> {
    text: &'a str,
    byte: usize,
    units: u32,
}

impl<'a> Utf16<'a> {
    pub fn new(text: &'a str) -> Self {
        Self { text, byte: 0, units: 0 }
    }

    /// `byte` must be at the border of a character.
    pub fn offset(&mut self, byte: usize) -> u32 {
        if byte < self.byte {
            (self.byte, self.units) = (0, 0);
        }
        self.units += self.text[self.byte..byte].encode_utf16().count() as u32;
        self.byte = byte;
        self.units
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The words of a text that is one group: what they are, and when.
    fn group(text: &str, said: &[(&str, f64, f64)], stop: f64) -> Vec<(String, f64, f64)> {
        let (words, end) = WordPlaces::new(text).group(text.len(), &own(said), 0.0, stop).unwrap();
        assert_eq!(end as usize, text.encode_utf16().count());
        words.iter().map(|word| (part(text, word), word.start, word.end)).collect()
    }

    fn own(said: &[(&str, f64, f64)]) -> Vec<Said> {
        said.iter().map(|(word, start, end)| (word.to_string(), *start, *end)).collect()
    }

    fn part(text: &str, word: &TimedWord) -> String {
        let units: Vec<u16> = text.encode_utf16().collect();
        String::from_utf16(&units[word.start_offset as usize..word.end_offset as usize]).unwrap()
    }

    fn texts(words: &[(String, f64, f64)]) -> Vec<&str> {
        words.iter().map(|(word, ..)| word.as_str()).collect()
    }

    #[test]
    fn places_are_in_utf16_units() {
        let words =
            group("Привіт, світе! 👋 Hello", &[("Привіт,", 0.0, 0.4), ("світе!", 0.5, 0.9), ("Hello", 1.0, 1.3)], 1.4);
        let expected = [("Привіт", 0.0, 0.4), ("світе", 0.5, 0.9), ("Hello", 1.0, 1.3)];
        assert_eq!(words, expected.map(|(word, start, end)| (word.to_string(), start, end)));
    }

    #[test]
    fn an_early_word_is_the_same_place_as_later_in_its_group() {
        let text = "Привіт, “світе!” 👋";
        let mut places = WordPlaces::new(text);
        let early = [(0, 13), (14, 31)].map(|(start, end)| places.early(start..end, 0.0, 1.0).unwrap());
        assert_eq!(early.each_ref().map(|word| part(text, word)), ["Привіт", "світе"]);
        let said = own(&[("Привіт,", 0.0, 1.0), ("“світе!”", 0.0, 1.0)]);
        let (words, _) = places.group(text.len(), &said, 0.0, 1.0).unwrap();
        assert_eq!(words.iter().map(|word| word.start_offset).collect::<Vec<_>>(), early.map(|word| word.start_offset));
        assert_eq!((places.early(1..13, 0.0, 1.0), places.early(3..3, 0.0, 1.0)), (None, None));
        assert_eq!(places.early(0..99, 0.0, 1.0), None);
    }

    #[test]
    fn a_word_that_is_not_there_is_passed_over() {
        let words = group(
            "Don’t stop now",
            &[("Don’t", 0.0, 0.3), ("xyzzy", 0.3, 0.4), ("stop", 0.4, 0.7), ("now", 0.8, 1.0)],
            1.0,
        );
        assert_eq!(texts(&words), ["Don’t", "stop", "now"]);
    }

    #[test]
    fn a_repeated_word_is_the_next_one() {
        let (words, _) = WordPlaces::new("the the end")
            .group(11, &own(&[("the", 0.0, 0.2), ("the", 0.3, 0.5), ("end", 0.6, 0.9)]), 0.0, 1.0)
            .unwrap();
        assert_eq!(words.iter().map(|word| word.start_offset).collect::<Vec<_>>(), [0, 4, 8]);
    }

    #[test]
    fn words_without_a_time_share_the_gap_by_their_length() {
        let words = group("One two three four", &[("One", 0.0, 1.0), ("four", 3.0, 4.0)], 4.0);
        assert_eq!(texts(&words), ["One", "two", "three", "four"]);
        assert_eq!((words[1].1, words[1].2, words[2].1, words[2].2), (1.0, 1.75, 1.75, 3.0));
        assert_eq!(texts(&group("Read _this_ __ now", &[("Read", 0.0, 1.0)], 4.0)), ["Read", "this", "now"]);
        let words = group("Alpha beta gamma", &[("beta", 1.0, 2.0)], 3.0);
        assert_eq!(words.iter().map(|word| (word.1, word.2)).collect::<Vec<_>>(), [(0.0, 1.0), (1.0, 2.0), (2.0, 3.0)]);
    }

    #[test]
    fn times_never_go_back_or_beyond_the_sound() {
        let words = group("a b c", &[("a", 0.5, 0.4), ("b", 0.3, 0.6), ("c", 0.7, 0.9)], 1.0);
        assert!(words.iter().all(|word| word.2 >= word.1));
        assert!(words.windows(2).all(|pair| pair[1].1 >= pair[0].2));
        let words = group("The end.", &[("The", 7.04, 7.11), ("end.", 7.11, 8.31)], 8.08);
        assert_eq!(words.iter().map(|word| word.2).collect::<Vec<_>>(), [7.11, 8.08]);
    }

    #[test]
    fn marks_around_a_word_are_no_part_of_it() {
        let said = [
            ("She", 0.0, 0.2),
            ("said", 0.2, 0.4),
            ("“don’t", 0.4, 0.7),
            ("worry.”", 0.7, 1.0),
            ("In", 1.0, 1.1),
            ("1999,", 1.1, 1.6),
            ("$2 million.", 1.6, 2.4),
        ];
        let words = group("She said “don’t worry.” In 1999, $2 million.", &said, 2.5);
        assert_eq!(texts(&words), ["She", "said", "don’t", "worry", "In", "1999", "$2 million"]);
    }

    #[test]
    fn only_whole_words_are_found() {
        let said = [
            ("I", 0.0, 0.1),
            ("have", 0.1, 0.3),
            ("two", 0.3, 0.5),
            ("cats", 0.5, 0.8),
            ("near", 0.8, 1.0),
            ("the", 1.0, 1.1),
            ("network", 1.1, 1.5),
        ];
        let words = group("I have 2 cats near the network", &said, 1.6);
        assert_eq!(texts(&words), ["I", "have", "2", "cats", "near", "the", "network"]);
        assert_eq!((words[3].1, words[6].1), (0.5, 1.1));
        assert_eq!(texts(&group("Hello!World", &[("Hello!", 0.0, 0.5), ("World", 0.5, 1.0)], 1.0)), ["Hello", "World"]);
    }

    #[test]
    fn a_group_without_a_known_word_has_none_and_the_next_one_finds_its_own() {
        let phrase = "“Hello,” again!";
        let text = format!("🛶 {phrase} {phrase}");
        let first = text.len() - phrase.len();
        for said in [&[][..], &[("different", 0.0, 1.0)]] {
            let mut places = WordPlaces::new(&text);
            assert_eq!(places.group(first, &own(said), 0.0, 2.0), Some((vec![], 19)));
            let (words, end) = places.group(text.len(), &own(&[("“Hello,”", 1.0, 3.0)]), 2.0, 4.0).unwrap();
            assert_eq!(words, [(20, 25, 2.0, 3.0).into(), (28, 33, 3.0, 4.0).into()]);
            assert_eq!(end as usize, text.encode_utf16().count());
        }
    }

    #[test]
    fn a_group_is_whole_characters_and_goes_on() {
        assert_eq!(WordPlaces::new("ще").group(1, &[], 0.0, 1.0), None);
        let mut places = WordPlaces::new("one two");
        places.group(4, &[], 0.0, 1.0).unwrap();
        assert_eq!(places.group(3, &[], 0.0, 1.0), None);
    }

    #[test]
    fn a_long_text_takes_no_longer_for_each_word() {
        let text = (0..40_000).map(|n| format!("w{n}")).collect::<Vec<_>>().join(" ");
        let said: Vec<Said> =
            (0..40_000).step_by(2).map(|n| (format!("w{n}"), f64::from(n), f64::from(n) + 0.5)).collect();
        let started = std::time::Instant::now();
        let (words, _) = WordPlaces::new(&text).group(text.len(), &said, 0.0, 40_000.0).unwrap();
        assert_eq!(words.len(), 40_000);
        assert!(started.elapsed().as_secs() < 5);
    }
}
