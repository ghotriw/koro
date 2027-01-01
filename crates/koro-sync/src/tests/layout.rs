//! What a folder the user chose can hold.

use super::*;

fn write(folder: &Shared, name: &str) {
    let path = folder.root.path().join(name);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, "x").unwrap();
}

#[test]
fn an_empty_folder_has_no_library_until_one_is_created() {
    let (folder, mac) = (Shared::new(), Device::new());
    write(&folder, ".DS_Store");
    assert_eq!(look(&folder).unwrap(), FolderState::Empty);
    assert!(folder.names("").is_empty());
    let id = create_library(&mac, &folder).unwrap();
    assert_eq!(look(&folder).unwrap(), FolderState::Library(id));
    assert!(matches!(create_library(&mac, &folder), Err(Error::NoLibrary(FolderState::Library(_)))));
}

#[test]
fn a_library_still_arriving_is_neither_empty_nor_replaced() {
    let (folder, mac, _) = pair();
    mac.sync(&folder);
    std::fs::remove_dir_all(folder.root.path().join("library")).unwrap();
    assert_eq!(look(&folder).unwrap(), FolderState::Arriving);
    assert!(matches!(create_library(&mac, &folder), Err(Error::NoLibrary(FolderState::Arriving))));
}

#[test]
fn a_folder_with_other_files_never_becomes_a_library() {
    for name in ["holiday.jpg", "objects/ab/readme.txt", "devices/mine.gz"] {
        let (folder, mac) = (Shared::new(), Device::new());
        write(&folder, name);
        assert_eq!(look(&folder).unwrap(), FolderState::OtherFiles, "{name}");
        assert!(create_library(&mac, &folder).is_err());
    }
}

#[test]
fn two_libraries_are_reported_and_none_is_chosen() {
    let (folder, mac, _) = pair();
    let options = mac.options(&folder);
    write(&folder, &format!("library/{}.json", Uuid::new_v4()));
    assert_eq!(look(&folder).unwrap(), FolderState::SeveralLibraries);
    let result = sync(&mac, &folder, &options, &Silent);
    assert!(matches!(result, Err(Error::NoLibrary(FolderState::SeveralLibraries))));
}

#[test]
fn another_library_is_refused_before_anything_changes() {
    let (folder, mac, phone) = pair();
    mac.add_named_folder("Mine");
    mac.sync(&folder);
    let options = Options { library: Uuid::new_v4(), ..phone.options(&folder) };
    assert!(matches!(sync(&phone, &folder, &options, &Silent), Err(Error::OtherLibrary { .. })));
    assert!(phone.folders().unwrap().is_empty());
}

#[test]
fn a_folder_that_is_gone_is_lost_access_and_no_empty_library() {
    let (folder, mac, _) = pair();
    mac.sync(&folder);
    let options = mac.options(&folder);
    let root = folder.root.path().to_owned();
    std::fs::remove_dir_all(&root).unwrap();
    let result = sync(&mac, &folder, &options, &Silent);
    assert!(matches!(result, Err(Error::Folder(FolderError::AccessLost))), "{result:?}");
    assert!(!root.exists());
}

#[test]
fn a_name_that_is_no_hash_never_becomes_a_path() {
    for hash in ["", "../../secret", &"a".repeat(63), &"A".repeat(64), &format!("../{}", "a".repeat(61))] {
        assert_eq!(crate::layout::object(hash), None);
    }
    let (hash, id) = ("a".repeat(64), Uuid::new_v4());
    assert_eq!(crate::layout::parse_manifest(&crate::layout::manifest(id, &hash)), Some((id, hash.clone())));
    assert_eq!(crate::layout::parse_manifest(&format!("devices/{id}/{hash} 2.gz")), None);
    assert_eq!(crate::layout::parse_object(&format!("objects/bb/{hash}")), None);
}

#[test]
fn a_file_put_beside_a_library_stops_nothing_and_stays() {
    let (folder, mac, phone) = pair();
    mac.add_named_folder("Mine");
    for name in ["holiday.jpg", "devices/mine.gz", "objects/ab/readme 2.txt"] {
        write(&folder, name);
    }
    settle(&folder, &[&mac, &phone]);
    assert_same(&[&mac, &phone]);
    assert!(folder.names("").contains(&"holiday.jpg".to_owned()));
}

/// iCloud can bring the folders before what is in them.
#[test]
fn folders_without_files_are_a_library_still_arriving() {
    for name in ["library", "devices", "objects/ab", "holiday"] {
        let (folder, mac) = (Shared::new(), Device::new());
        std::fs::create_dir_all(folder.root.path().join(name)).unwrap();
        let state = if name == "holiday" { FolderState::OtherFiles } else { FolderState::Arriving };
        assert_eq!(look(&folder).unwrap(), state, "{name}");
        assert!(create_library(&mac, &folder).is_err());
    }
}
