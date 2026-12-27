-- The columns are explained at the records of `records.rs`. IDs are 16 bytes, moments milliseconds since 1970, and
-- values with parts are JSON. A change here raises `FORMAT` in `store.rs`.

CREATE TABLE library (
    id BLOB PRIMARY KEY
) STRICT, WITHOUT ROWID;

CREATE TABLE folders (
    id BLOB PRIMARY KEY,
    name TEXT NOT NULL,
    icon TEXT NOT NULL,
    kind TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    version INTEGER NOT NULL,
    observed_version INTEGER NOT NULL,
    sort_position INTEGER NOT NULL,
    parent_id BLOB,
    moved_at INTEGER,
    cover_file TEXT,
    cover_hash TEXT,
    awaited_cover_hash TEXT,
    continuous_playback TEXT NOT NULL,
    credits TEXT NOT NULL,
    language TEXT,
    description TEXT,
    last_entry TEXT NOT NULL,
    last_activity_at INTEGER NOT NULL,
    reading_place TEXT,
    speech TEXT,
    book_data_hash TEXT
) STRICT;

CREATE TABLE books (
    folder_id BLOB PRIMARY KEY REFERENCES folders (id) ON DELETE CASCADE,
    data TEXT NOT NULL,
    source_file TEXT
) STRICT;

CREATE TABLE entries (
    id BLOB PRIMARY KEY,
    folder_id BLOB NOT NULL REFERENCES folders (id) ON DELETE CASCADE,
    moved_at INTEGER,
    title TEXT NOT NULL,
    kind TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    version INTEGER NOT NULL,
    observed_version INTEGER NOT NULL,
    text_version INTEGER NOT NULL,
    text_updated_at INTEGER,
    sort_order TEXT NOT NULL,
    is_primary INTEGER NOT NULL,
    source_hash TEXT NOT NULL,
    text TEXT NOT NULL,
    text_length INTEGER NOT NULL,
    finished TEXT NOT NULL,
    place TEXT,
    listened TEXT,
    audio TEXT,
    audio_file TEXT,
    audio_is_freed INTEGER NOT NULL,
    audio_source TEXT NOT NULL,
    deleted_recordings TEXT NOT NULL
) STRICT;

CREATE INDEX entries_by_folder ON entries (folder_id);

-- Read only when an entry opens, never by lists.
CREATE TABLE texts (
    entry_id BLOB PRIMARY KEY REFERENCES entries (id) ON DELETE CASCADE,
    source BLOB NOT NULL
) STRICT;

CREATE TABLE timings (
    entry_id BLOB PRIMARY KEY REFERENCES entries (id) ON DELETE CASCADE,
    words BLOB NOT NULL
) STRICT;

-- Not bound to its entry: one that comes from another device can be here before it.
CREATE TABLE notes (
    id BLOB PRIMARY KEY,
    entry_id BLOB NOT NULL,
    quote TEXT NOT NULL,
    comment TEXT NOT NULL,
    range TEXT,
    text TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    version INTEGER NOT NULL,
    observed_version INTEGER NOT NULL
) STRICT;

CREATE INDEX notes_by_entry ON notes (entry_id);

CREATE TABLE tombstones (
    id BLOB PRIMARY KEY,
    kind TEXT NOT NULL,
    deleted_at INTEGER NOT NULL,
    version INTEGER,
    with_folders TEXT NOT NULL
) STRICT;
