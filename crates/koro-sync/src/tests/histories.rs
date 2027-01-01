//! Random changes on three devices that share a folder which delays, loses and damages files.

use std::sync::atomic::{AtomicU64, Ordering};

use super::*;

struct Chance(u64);

impl Chance {
    fn below(&mut self, count: usize) -> usize {
        // SplitMix64.
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        ((z ^ (z >> 31)) % count as u64) as usize
    }

    fn one<T: Clone>(&mut self, of: &[T]) -> Option<T> {
        if of.is_empty() { None } else { Some(of[self.below(of.len())].clone()) }
    }
}

fn change(device: &Device, chance: &mut Chance, number: usize) {
    let folders: Vec<_> = device.folders().unwrap().into_iter().filter(|folder| folder.name != "Test Book").collect();
    let Some(folder) = chance.one(&folders) else {
        device.add_named_folder(&format!("Folder {number}"));
        return;
    };
    let entry = chance.one(&device.entries(folder.id).unwrap());
    let text = format!("one text {number} {}", chance.below(1_000_000));
    match (chance.below(12), entry) {
        (0, _) => _ = device.add_named_folder(&format!("Folder {number}")),
        (1, _) if folders.len() > 2 => device.delete_folder(folder.id, folder.members).unwrap(),
        (2 | 3, _) | (_, None) => _ = device.add_text(folder.id, &text),
        (4, Some(entry)) => device.rename(entry.id, &text),
        (5 | 6, Some(entry)) => {
            let body = device.markdown(entry.id).unwrap();
            let change = TextChange { from: body, to: text };
            device.edit_entry(entry.id, None, Some(change), entry.audio_hash.as_deref()).unwrap();
        }
        (7, Some(entry)) => device.delete_entry(entry.id).unwrap(),
        (8 | 9, Some(entry)) => _ = device.add_audio(entry.id, &text, false),
        (10, Some(entry)) => {
            let to = chance.one(&folders).unwrap();
            device.move_entry(entry.id, to.id).unwrap();
        }
        (_, Some(entry)) => device.save_reading_place(entry.id, 4, &entry.text).unwrap(),
    }
}

fn run(seed: u64) {
    let mut chance = Chance(seed);
    let folder = Shared::new();
    let mut devices = [Device::new(), Device::new(), Device::new()];
    create_library(&devices[0], &folder).unwrap();
    devices[0].import();
    let mut states: [Option<TempDir>; 3] = Default::default();
    for number in 0..40 {
        let index = chance.below(3);
        let device = &mut devices[index];
        match chance.below(12) {
            0..6 => change(device, &mut chance, number),
            6 => states[index] = Some(device.state()),
            // Started over, or an older state.
            7 if chance.below(3) == 0 => device.go_back(states[index].as_ref().map(|state| state.path())),
            _ => {
                match chance.below(6) {
                    0 => folder.delay(&format!("objects/{:x}", chance.below(16)), FOR_EVER),
                    1 => folder.delay("devices/", 2),
                    // Lost. Somebody has the contents, or nobody needs them.
                    2 => {
                        if let Some(name) = chance.one(&folder.names("devices/")) {
                            folder.disk.delete(&name).unwrap();
                        }
                    }
                    3 => {
                        if let Some(name) = chance.one(&folder.names("objects/")) {
                            std::fs::write(folder.root.path().join(name), "damaged").unwrap();
                        }
                    }
                    4 => _ = folder.refused.lock().unwrap().insert(format!("objects/{:x}", chance.below(16))),
                    _ => {}
                }
                let device_of = |name: String| crate::layout::parse_manifest(&name).unwrap().0;
                let others = folder.names("devices/").into_iter().map(device_of);
                let others: Vec<_> = others.filter(|id| *id != device.sync_device().unwrap()).collect();
                let wish = match chance.below(6) {
                    0 | 1 => Some(Wish::CleanUp),
                    2 => chance.one(&others).map(|device| Wish::Forget { device, anyway: false }),
                    _ => None,
                };
                let options = Options { wish, ..device.options(&folder) };
                if let Err(error) = sync(device, &folder, &options, &Silent) {
                    assert!(matches!(error, Error::Folder(FolderError::Full)), "{error:?}");
                }
                device.check();
                folder.bring_all();
                folder.refused.lock().unwrap().clear();
            }
        }
    }
    let all = [&devices[0], &devices[1], &devices[2]];
    settle(&folder, &all);
    assert_same(&all);
    all.iter().for_each(|device| device.check());
    for (one, other) in [(0, 1), (1, 2), (2, 0)] {
        assert!(!all[one].lacks_something_of(&all[other].manifest().unwrap()).unwrap(), "nothing is left behind");
    }
}

/// `KORO_SEEDS=100..400` tries others.
#[test]
fn any_changes_through_a_bad_folder_give_one_library() {
    let seeds = std::env::var("KORO_SEEDS").unwrap_or("0..24".into());
    let (first, end) = seeds.split_once("..").expect("a range");
    let (next, end) = (AtomicU64::new(first.parse().unwrap()), end.parse().unwrap());
    std::thread::scope(|scope| {
        for _ in 0..4 {
            scope.spawn(|| {
                loop {
                    let seed = next.fetch_add(1, Ordering::Relaxed);
                    if seed >= end {
                        return;
                    }
                    if let Err(error) = std::panic::catch_unwind(|| run(seed)) {
                        eprintln!("KORO_SEEDS={seed}..{}", seed + 1);
                        std::panic::resume_unwind(error);
                    }
                }
            });
        }
    });
}
