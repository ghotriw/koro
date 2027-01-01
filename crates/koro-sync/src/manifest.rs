//! The file in which a device says what its library has.

use std::collections::BTreeSet;
use std::fs::File;
use std::io::{Read, Write};
use std::path::Path;

use flate2::Compression;
use flate2::read::GzDecoder;
use flate2::write::GzEncoder;
use koro_library::{Manifest, Time, Uuid};
use serde::{Deserialize, Serialize};

/// Everything that two devices have to agree on. Another one of any of them makes the manifest unreadable for this device.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Format {
    /// Of the folder, the records and the rules of the merge.
    pub sync: u32,
    pub document: i64,
    /// Places, notes and timings count in a projected text.
    pub projection: u32,
}

impl Format {
    pub const OWN: Self =
        Self { sync: 1, document: koro_book::SCHEMA_VERSION, projection: koro_book::PROJECTION_VERSION };

    pub fn is_newer(&self) -> bool {
        self.sync > Self::OWN.sync || self.document > Self::OWN.document || self.projection > Self::OWN.projection
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Header {
    pub format: Format,
    pub library: Uuid,
    pub device: Uuid,
    pub device_name: String,
    pub published_at: Time,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DeviceManifest {
    pub header: Header,
    /// Files this device found damaged in the folder, by hash. Whoever has the contents puts them there again: it would not
    /// notice by itself, since it never reads what it has.
    pub damaged: BTreeSet<String>,
    pub manifest: Manifest,
}

#[derive(Debug)]
pub enum Unreadable {
    OtherFormat(Header),
    Damaged,
}

/// Far more than any library says. A damaged file must not fill the memory.
const LARGEST: u64 = 1 << 30;

impl DeviceManifest {
    pub fn read(file: &Path) -> std::io::Result<Result<Self, Unreadable>> {
        #[derive(Deserialize)]
        struct HeaderOnly {
            header: Header,
        }
        let mut json = vec![];
        let file = File::open(file)?;
        if GzDecoder::new(file).take(LARGEST).read_to_end(&mut json).is_err() {
            return Ok(Err(Unreadable::Damaged));
        }
        // First: one of another format may not be readable at all.
        let Ok(HeaderOnly { header }) = serde_json::from_slice(&json) else { return Ok(Err(Unreadable::Damaged)) };
        if header.format != Format::OWN {
            return Ok(Err(Unreadable::OtherFormat(header)));
        }
        let read = serde_json::from_slice::<Self>(&json).ok().filter(|read| read.manifest.is_sound());
        Ok(read.ok_or(Unreadable::Damaged))
    }

    pub fn write(&self, destination: &Path) -> std::io::Result<()> {
        let mut file = GzEncoder::new(File::create(destination)?, Compression::default());
        file.write_all(&serde_json::to_vec(self)?)?;
        file.finish()?.sync_all()
    }

    /// The hash of what it says, whenever that was.
    pub fn contents(&self) -> std::io::Result<String> {
        let mut undated = self.clone();
        undated.header.published_at = Time::default();
        Ok(koro_book::sha256_hex(&serde_json::to_vec(&undated)?))
    }
}
