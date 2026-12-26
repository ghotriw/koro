use std::ops::Range;

/// Finds spoken words in the text they come from, one after another.
pub(crate) struct WordPlaces<'a> {
    text: &'a str,
    /// Where the next word is looked for, in bytes.
    next: usize,
    utf16: Utf16<'a>,
}

impl<'a> WordPlaces<'a> {
    pub fn new(text: &'a str) -> Self {
        Self { text, next: 0, utf16: Utf16::new(text) }
    }

    /// The place of `word` in UTF-16 units, looked for before the byte `end`; none when it is not there.
    pub fn find(&mut self, word: &str, end: usize) -> Option<Range<u32>> {
        let rest = self.text.get(self.next..end)?;
        let start = self.next + rest.find(word)?;
        self.next = start + word.len();
        Some(self.utf16.offset(start)..self.utf16.offset(self.next))
    }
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

    #[test]
    fn places_are_in_utf16_units() {
        let text = "🌅 Dawn, dawn — ещё dawn";
        let mut places = WordPlaces::new(text);
        assert_eq!(places.find("Dawn,", text.len()), Some(3..8));
        assert_eq!(places.find("dawn", text.len()), Some(9..13));
        assert_eq!(places.find("absent", text.len()), None);
        assert_eq!(places.find("dawn", text.len()), Some(20..24));
    }

    #[test]
    fn a_word_is_not_looked_for_behind_the_end() {
        assert_eq!(WordPlaces::new("one two").find("two", 4), None);
    }
}
