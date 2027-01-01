//! The voices a user can choose from.

use crate::pack::Pack;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Voice {
    /// As a book names it: `phonon:Teddy`.
    pub id: String,
    pub name: String,
    /// `en-US` or `en-GB`.
    pub locale: String,
    pub is_female: bool,
}

/// The narrators of Phonon, from the catalog of its voices. The others in its packs are made for roles, not to read a book.
const PHONON: [(&str, bool, &[&str]); 4] = [
    ("en-US", true, &["Zoey", "Juniper", "Everly", "Harper", "Hadley", "Delia", "Marlowe", "Brooklyn"]),
    ("en-US", false, &["Easton", "Micah", "Trevor", "Russell", "Preston", "Miles", "Sterling"]),
    ("en-GB", true, &["Maeve", "Freya", "Pippa", "Elodie-Rose", "Imogen", "Lottie", "Bryony", "Tilly"]),
    ("en-GB", false, &["Alfie", "Hugh", "Edwin", "Spencer", "Toby", "Teddy", "Reuben"]),
];

/// Those of the packs by name, also before a model is here. Without a pack of Phonon, all of its narrators: then its model was
/// put there by hand.
pub fn voices(packs: &[Pack]) -> Vec<Voice> {
    let pack = packs.iter().find(|pack| pack.id == "phonon");
    let has = |name: &str| {
        pack.is_none_or(|pack| pack.files.iter().any(|file| file.path == format!("voices/{name}.safetensors")))
    };
    let mut voices: Vec<_> = PHONON
        .iter()
        .flat_map(|(locale, is_female, names)| names.iter().map(move |name| (locale, *is_female, *name)))
        .filter(|(_, _, name)| has(name))
        .map(|(locale, is_female, name)| Voice {
            id: format!("phonon:{name}"),
            name: name.into(),
            locale: locale.to_string(),
            is_female,
        })
        .collect();
    voices.sort_by(|a, b| a.name.cmp(&b.name));
    voices
}
