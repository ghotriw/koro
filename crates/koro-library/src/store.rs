//! The SQLite store: opening it, its schema, and records as rows.

use std::ops::{Deref, DerefMut};
use std::path::{Path, PathBuf};
use std::time::Duration;

use rusqlite::types::{Assign, FromSql, FromSqlError, FromSqlResult, ToSql, ValueRef};
use rusqlite::{Connection, OptionalExtension, Row, TransactionBehavior};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::error::{Error, Result};

/// Raised by a change of `schema.sql` that an older store does not fit.
pub const FORMAT: i64 = 2;
/// "Koro", which tells the store from another program's.
const APPLICATION: i64 = 0x4B6F_726F;

pub const FILE_NAME: &str = "library.sqlite";

/// The files of the store: the database and its write-ahead log.
pub fn paths(root: &Path) -> [PathBuf; 3] {
    // The database last: without its log it is whole, only older.
    ["-wal", "-shm", ""].map(|suffix| root.join(format!("{FILE_NAME}{suffix}")))
}

/// Opens the store, and makes one where there is none. One that cannot be read, or that has another format, is left as
/// it is.
pub fn open(root: &Path) -> Result<Connection> {
    let mut store = Connection::open(root.join(FILE_NAME))?;
    store.busy_timeout(Duration::from_secs(5))?;
    let number = |name| store.pragma_query_value(None, name, |row| row.get::<_, i64>(0));
    let (application, format) = (number("application_id")?, number("user_version")?);
    let tables: i64 = store.query_row("SELECT count(*) FROM sqlite_schema", [], |row| row.get(0))?;
    // Made whole or not at all, so one without anything in it is new: the app ended while it was made.
    let is_new = application == 0 && format == 0 && tables == 0;
    if !is_new && (application, format) != (APPLICATION, FORMAT) {
        return Err(Error::OtherFormat { found: format });
    }
    store.pragma_update(None, "journal_mode", "WAL")?;
    // A change is on the disk before the files it replaced are deleted.
    store.pragma_update(None, "synchronous", "FULL")?;
    store.pragma_update(None, "foreign_keys", true)?;
    if is_new {
        let change = store.transaction_with_behavior(TransactionBehavior::Immediate)?;
        change.execute_batch(include_str!("schema.sql"))?;
        change.execute("INSERT INTO library (id) VALUES (?)", [Uuid::new_v4()])?;
        change.pragma_update(None, "application_id", APPLICATION)?;
        change.pragma_update(None, "user_version", FORMAT)?;
        change.commit()?;
    }
    remove_old(&store)?;
    crate::jobs::prepare(&store)?;
    crate::chosen::prepare(&store)?;
    crate::shared::prepare(&store)?;
    Ok(store)
}

/// What a store made during the development still has. It goes before the release: then no store has any of it.
fn remove_old(store: &Connection) -> Result<()> {
    let has = |table: &str, column: &str| {
        store.prepare("SELECT 1 FROM pragma_table_info(?) WHERE name = ?")?.exists([table, column])
    };
    if has("entries", "audio_source")? {
        store.execute_batch("ALTER TABLE entries DROP COLUMN audio_source")?;
    }
    // Audio that was removed stayed in the record, marked. Now it has none.
    if has("entries", "audio_is_freed")? {
        store.execute_batch(
            "BEGIN IMMEDIATE;
             DELETE FROM timings WHERE entry_id IN (SELECT id FROM entries WHERE audio_is_freed);
             UPDATE entries SET audio = NULL, listened = NULL WHERE audio_is_freed;
             ALTER TABLE entries DROP COLUMN audio_is_freed;
             COMMIT",
        )?;
    }
    // The jobs are asked for again.
    if has("jobs", "id")? && !has("jobs", "chosen")? {
        store.execute_batch("DROP TABLE jobs")?;
    }
    Ok(())
}

/// A second connection for reading, which a long change does not hold up.
pub fn open_reader(root: &Path) -> Result<Connection> {
    let store = Connection::open(root.join(FILE_NAME))?;
    store.busy_timeout(Duration::from_secs(5))?;
    store.pragma_update(None, "query_only", true)?;
    Ok(store)
}

/// A row of a table whose first column is its key.
pub trait Record: Sized {
    const TABLE: &str;
    const COLUMNS: &[&str];

    fn read(row: &Row) -> rusqlite::Result<Self>;
    fn values(&self) -> Vec<&dyn ToSql>;

    /// The records `condition` lets through, such as `WHERE folder_id = ?`.
    fn select(store: &Connection, condition: &str, values: impl rusqlite::Params) -> Result<Vec<Self>> {
        let sql = format!("SELECT {} FROM {} {condition}", Self::COLUMNS.join(", "), Self::TABLE);
        let mut query = store.prepare_cached(&sql)?;
        let rows = query.query_map(values, Self::read)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    fn all(store: &Connection) -> Result<Vec<Self>> {
        Self::select(store, "", [])
    }

    fn find(store: &Connection, id: Uuid) -> Result<Option<Self>> {
        Ok(Self::select(store, &format!("WHERE {} = ?", Self::COLUMNS[0]), [id])?.pop())
    }

    /// Adds the record or changes the one with its key.
    fn save(&self, store: &Connection) -> Result<()> {
        let (key, columns) = (Self::COLUMNS[0], Self::COLUMNS.join(", "));
        let places = vec!["?"; Self::COLUMNS.len()].join(", ");
        // Not REPLACE, which deletes the row first, and with it what belongs to it.
        let changes: Vec<_> = Self::COLUMNS[1..].iter().map(|name| format!("{name} = excluded.{name}")).collect();
        let sql = format!(
            "INSERT INTO {} ({columns}) VALUES ({places}) ON CONFLICT ({key}) DO UPDATE SET {}",
            Self::TABLE,
            changes.join(", ")
        );
        store.prepare_cached(&sql)?.execute(self.values().as_slice())?;
        Ok(())
    }
}

/// Declares a struct and the table it is a row of. The columns are its fields.
macro_rules! record {
    (
        $(#[$attribute:meta])*
        $name:ident in $table:literal { $($(#[$field_attribute:meta])* $field:ident: $type:ty,)* }
    ) => {
        $(#[$attribute])*
        #[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize)]
        pub struct $name { $($(#[$field_attribute])* pub $field: $type,)* }

        impl $crate::store::Record for $name {
            const TABLE: &str = $table;
            const COLUMNS: &[&str] = &[$(stringify!($field)),*];

            fn read(row: &rusqlite::Row) -> rusqlite::Result<Self> {
                Ok(Self { $($field: row.get(stringify!($field))?,)* })
            }

            fn values(&self) -> Vec<&dyn rusqlite::ToSql> {
                vec![$(&self.$field),*]
            }
        }
    };
}
pub(crate) use record;

/// A value that is stored whole, as JSON: its parts mean nothing apart.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Json<T>(pub T);

impl<T> Deref for Json<T> {
    type Target = T;
    fn deref(&self) -> &T {
        &self.0
    }
}

impl<T> DerefMut for Json<T> {
    fn deref_mut(&mut self) -> &mut T {
        &mut self.0
    }
}

impl<T: Serialize> ToSql for Json<T> {
    fn to_sql(&self, to: Assign) -> rusqlite::Result<()> {
        let json = serde_json::to_string(&self.0).map_err(|e| rusqlite::Error::ToSqlConversionFailure(e.into()))?;
        json.to_sql(to)
    }
}

impl<T: DeserializeOwned> FromSql for Json<T> {
    fn column_result(value: ValueRef<'_>) -> FromSqlResult<Self> {
        serde_json::from_str(value.as_str()?).map(Self).map_err(|error| FromSqlError::Other(error.into()))
    }
}

/// Declares an enum without data that is stored as a word.
macro_rules! words {
    ($(#[$attribute:meta])* $name:ident { $($(#[$case_attribute:meta])* $case:ident = $word:literal,)* }) => {
        $(#[$attribute])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, serde::Serialize, serde::Deserialize)]
        pub enum $name { $($(#[$case_attribute])* #[serde(rename = $word)] $case,)* }

        impl rusqlite::ToSql for $name {
            fn to_sql(&self, to: rusqlite::types::Assign) -> rusqlite::Result<()> {
                match self { $(Self::$case => $word,)* }.to_sql(to)
            }
        }

        impl rusqlite::types::FromSql for $name {
            fn column_result(value: rusqlite::types::ValueRef<'_>) -> rusqlite::types::FromSqlResult<Self> {
                match value.as_str()? {
                    $($word => Ok(Self::$case),)*
                    other => Err(rusqlite::types::FromSqlError::Other(format!("unknown word {other}").into())),
                }
            }
        }
    };
}
pub(crate) use words;

/// One value of a query that finds a row or none.
pub fn value<T: FromSql>(store: &Connection, sql: &str, id: Uuid) -> Result<Option<T>> {
    Ok(store.prepare_cached(sql)?.query_row([id], |row| row.get(0)).optional()?)
}
