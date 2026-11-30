//! Boards: named, colored groups the user puts entries in (linuxre.md, feature 2).
//! An entry can be in several boards; deleting a board keeps its entries in the history.

use rusqlite::{Connection, OptionalExtension, params};
use serde::Serialize;

pub type Error = Box<dyn std::error::Error + Send + Sync>;

pub const MAX_NAME_CHARS: usize = 40;

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct Board {
    pub id: String,
    pub name: String,
    /// `#RRGGBB`.
    pub color: String,
    pub position: f64,
    pub entry_count: i64,
}

/// All boards in display order, with how many entries each holds. Boards waiting to be deleted
/// in the cloud are left out.
pub fn list(conn: &Connection) -> rusqlite::Result<Vec<Board>> {
    let mut stmt = conn.prepare_cached(
        "SELECT b.id, b.name, b.color, b.position,
                (SELECT count(*) FROM entry_boards eb WHERE eb.board_id = b.id)
           FROM boards b
          WHERE b.sync_status <> 'pending_remote_delete'
          ORDER BY b.position, b.created_at",
    )?;
    let rows = stmt.query_map([], |r| {
        Ok(Board {
            id: r.get(0)?,
            name: r.get(1)?,
            color: r.get(2)?,
            position: r.get(3)?,
            entry_count: r.get(4)?,
        })
    })?;
    rows.collect()
}

fn get(conn: &Connection, id: &str) -> Result<Board, Error> {
    list(conn)?
        .into_iter()
        .find(|b| b.id == id)
        .ok_or_else(|| format!("board {id} not found").into())
}

fn clean_name(name: &str) -> Result<String, Error> {
    let name = name.trim();
    if name.is_empty() {
        return Err("the board needs a name".into());
    }
    if name.chars().count() > MAX_NAME_CHARS {
        return Err(format!("board names are limited to {MAX_NAME_CHARS} characters").into());
    }
    Ok(name.to_string())
}

/// Accepts `#RRGGBB` (any case) and returns it uppercased.
fn clean_color(color: &str) -> Result<String, Error> {
    let c = color.trim();
    let ok = c.len() == 7 && c.starts_with('#') && c[1..].chars().all(|ch| ch.is_ascii_hexdigit());
    if !ok {
        return Err(format!("board color must look like #RRGGBB, got {color:?}").into());
    }
    Ok(c.to_ascii_uppercase())
}

/// Creates a board at the end of the list.
pub fn create(conn: &Connection, name: &str, color: &str, now_ms: i64) -> Result<Board, Error> {
    let name = clean_name(name)?;
    let color = clean_color(color)?;
    let id = uuid::Uuid::now_v7().to_string();
    conn.execute(
        "INSERT INTO boards (id, name, color, position, created_at, updated_at)
         VALUES (?1, ?2, ?3, (SELECT coalesce(max(position), 0) + 1 FROM boards), ?4, ?4)",
        params![id, name, color, now_ms],
    )?;
    get(conn, &id)
}

/// Renames and/or recolors a board.
pub fn update(conn: &Connection, id: &str, name: &str, color: &str, now_ms: i64) -> Result<Board, Error> {
    let name = clean_name(name)?;
    let color = clean_color(color)?;
    let n = conn.execute(
        "UPDATE boards SET name = ?2, color = ?3, updated_at = ?4 WHERE id = ?1",
        params![id, name, color, now_ms],
    )?;
    if n == 0 {
        return Err(format!("board {id} not found").into());
    }
    get(conn, id)
}

/// Deletes a board. Its entries stay in the history (only the links go, by cascade).
pub fn delete(conn: &Connection, id: &str) -> rusqlite::Result<bool> {
    Ok(conn.execute("DELETE FROM boards WHERE id = ?1", [id])? > 0)
}

/// Puts an entry in a board (no-op if it is already there).
pub fn add_entry(conn: &Connection, entry_id: &str, board_id: &str, now_ms: i64) -> rusqlite::Result<()> {
    conn.execute(
        "INSERT OR IGNORE INTO entry_boards (entry_id, board_id, added_at) VALUES (?1, ?2, ?3)",
        params![entry_id, board_id, now_ms],
    )?;
    Ok(())
}

/// Takes an entry out of a board (no-op if it wasn't there).
pub fn remove_entry(conn: &Connection, entry_id: &str, board_id: &str) -> rusqlite::Result<()> {
    conn.execute(
        "DELETE FROM entry_boards WHERE entry_id = ?1 AND board_id = ?2",
        params![entry_id, board_id],
    )?;
    Ok(())
}

/// Whether a board with this id exists.
pub fn exists(conn: &Connection, id: &str) -> rusqlite::Result<bool> {
    conn.query_row("SELECT 1 FROM boards WHERE id = ?1", [id], |_| Ok(()))
        .optional()
        .map(|r| r.is_some())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{classify::Kind, db, testutil::add};

    #[test]
    fn create_list_update_delete() {
        let conn = db::open_in_memory().unwrap();
        let a = create(&conn, "  Work  ", "#3b82f6", 10).unwrap();
        let b = create(&conn, "Design", "#EC4899", 11).unwrap();
        assert_eq!(a.name, "Work");
        assert_eq!(a.color, "#3B82F6");
        assert!(b.position > a.position);
        assert_eq!(list(&conn).unwrap().iter().map(|b| &b.name).collect::<Vec<_>>(), ["Work", "Design"]);

        let a2 = update(&conn, &a.id, "Office", "#22C55E", 12).unwrap();
        assert_eq!((a2.name.as_str(), a2.color.as_str()), ("Office", "#22C55E"));

        assert!(delete(&conn, &a.id).unwrap());
        assert!(!delete(&conn, &a.id).unwrap());
        assert!(!exists(&conn, &a.id).unwrap());
        assert_eq!(list(&conn).unwrap(), vec![b]);
    }

    #[test]
    fn validation() {
        let conn = db::open_in_memory().unwrap();
        assert!(create(&conn, "   ", "#FFFFFF", 0).is_err());
        assert!(create(&conn, &"x".repeat(MAX_NAME_CHARS + 1), "#FFFFFF", 0).is_err());
        for bad in ["red", "#FFF", "#GGGGGG", "FFFFFF", "#FFFFFF00"] {
            assert!(create(&conn, "ok", bad, 0).is_err(), "{bad}");
        }
        assert!(update(&conn, "missing", "ok", "#FFFFFF", 0).is_err());
        assert!(list(&conn).unwrap().is_empty());
    }

    #[test]
    fn entries_in_boards_and_cascade() {
        let conn = db::open_in_memory().unwrap();
        let e = add(&conn, Kind::Text, "hello", None, 1);
        let b = create(&conn, "Work", "#3B82F6", 0).unwrap();
        add_entry(&conn, &e, &b.id, 5).unwrap();
        add_entry(&conn, &e, &b.id, 6).unwrap(); // already there: ignored
        assert_eq!(list(&conn).unwrap()[0].entry_count, 1);

        remove_entry(&conn, &e, &b.id).unwrap();
        assert_eq!(list(&conn).unwrap()[0].entry_count, 0);

        add_entry(&conn, &e, &b.id, 7).unwrap();
        delete(&conn, &b.id).unwrap();
        let (links, entries): (i64, i64) = conn
            .query_row(
                "SELECT (SELECT count(*) FROM entry_boards), (SELECT count(*) FROM entries)",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!((links, entries), (0, 1));
    }

    #[test]
    fn unknown_entry_is_rejected() {
        let conn = db::open_in_memory().unwrap();
        let b = create(&conn, "Work", "#3B82F6", 0).unwrap();
        assert!(add_entry(&conn, "nope", &b.id, 0).is_err());
    }
}
