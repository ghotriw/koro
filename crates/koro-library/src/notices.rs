//! What a change touched, noted by the store itself: triggers of its writing connection see every row that a command, a
//! merge or a deletion with a folder changes, and no command can forget to tell of it.

use std::collections::HashSet;

use rusqlite::Connection;
use uuid::Uuid;

use crate::error::Result;
use crate::records::{EntryRecord, FolderRecord, NoteRecord};
use crate::store::Record;

/// What a change touched. The app asks again for what it shows of it; what is gone was deleted. A record that was stored
/// as it was is not touched.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Changes {
    /// Also when only the place of the user in them is another, or an entry came or went.
    pub folders: HashSet<Uuid>,
    /// Added, deleted, moved, or changed in anything but the place of the user.
    pub entries: HashSet<Uuid>,
    /// Entries where only the place of the user is another. It is saved often.
    pub places: HashSet<Uuid>,
    /// Entries whose notes changed.
    pub notes: HashSet<Uuid>,
}

/// The columns of an entry with the place of the user.
const PLACE: [&str; 2] = ["place", "listened"];

/// Begins to note what is changed through this connection.
pub fn watch(store: &Connection) -> Result<()> {
    let (places, others): (Vec<&str>, Vec<&str>) =
        EntryRecord::COLUMNS.iter().partition(|column| PLACE.contains(column));
    // In memory: a phone may have no folder for temporary files.
    let mut sql = String::from("PRAGMA temp_store = MEMORY; CREATE TEMP TABLE touched (kind TEXT, id BLOB);");
    let mut trigger = |event: &str, table: &str, changed: &[&str], touched: &[(&str, &str)]| {
        let differs: Vec<_> = changed.iter().map(|column| format!("OLD.{column} IS NOT NEW.{column}")).collect();
        let when = if differs.is_empty() { String::new() } else { format!("WHEN {}", differs.join(" OR ")) };
        let notes: String =
            touched.iter().map(|(kind, id)| format!("INSERT INTO touched VALUES ('{kind}', {id});")).collect();
        let name = format!("{table}_{event}_{}", changed.first().unwrap_or(&"any"));
        sql += &format!("CREATE TEMP TRIGGER {name} AFTER {event} ON main.{table} {when} BEGIN {notes} END;");
    };
    trigger("INSERT", FolderRecord::TABLE, &[], &[("folder", "NEW.id")]);
    trigger("DELETE", FolderRecord::TABLE, &[], &[("folder", "OLD.id")]);
    trigger("UPDATE", FolderRecord::TABLE, FolderRecord::COLUMNS, &[("folder", "NEW.id")]);

    trigger("INSERT", EntryRecord::TABLE, &[], &[("entry", "NEW.id"), ("folder", "NEW.folder_id")]);
    trigger("DELETE", EntryRecord::TABLE, &[], &[("entry", "OLD.id"), ("folder", "OLD.folder_id")]);
    trigger("UPDATE", EntryRecord::TABLE, &others, &[("entry", "NEW.id")]);
    trigger("UPDATE", EntryRecord::TABLE, &places, &[("place", "NEW.id")]);
    let both = [("folder", "OLD.folder_id"), ("folder", "NEW.folder_id")];
    trigger("UPDATE", EntryRecord::TABLE, &["folder_id"], &both);

    trigger("INSERT", NoteRecord::TABLE, &[], &[("note", "NEW.entry_id")]);
    trigger("DELETE", NoteRecord::TABLE, &[], &[("note", "OLD.entry_id")]);
    let both = [("note", "OLD.entry_id"), ("note", "NEW.entry_id")];
    trigger("UPDATE", NoteRecord::TABLE, NoteRecord::COLUMNS, &both);
    Ok(store.execute_batch(&sql)?)
}

/// What was noted since the last time. A change that is undone takes its notices with it.
pub fn take(store: &Connection) -> Result<Changes> {
    let mut changes = Changes::default();
    let mut query = store.prepare_cached("SELECT DISTINCT kind, id FROM touched")?;
    let mut rows = query.query([])?;
    while let Some(row) = rows.next()? {
        let touched = match row.get_ref(0)?.as_str().map_err(rusqlite::Error::from)? {
            "folder" => &mut changes.folders,
            "entry" => &mut changes.entries,
            "place" => &mut changes.places,
            _ => &mut changes.notes,
        };
        touched.insert(row.get(1)?);
    }
    store.prepare_cached("DELETE FROM touched")?.execute([])?;
    changes.places.retain(|id| !changes.entries.contains(id));
    Ok(changes)
}
