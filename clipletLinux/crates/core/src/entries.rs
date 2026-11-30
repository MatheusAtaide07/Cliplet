//! Actions the user takes on a single history entry from the app: delete it, send it to the
//! cloud, read its content back to put it on the clipboard. Also the device list used by the
//! device filter.

use std::path::{Path, PathBuf};

use rusqlite::{Connection, OptionalExtension};
use serde::Serialize;

use crate::retention::{is_media_path, remove_media};

/// Deletes an entry and its file in `media/`. Returns false if there was no such entry.
/// The row goes first, so the database never points at a missing file.
pub fn delete(conn: &Connection, data_dir: &Path, id: &str) -> rusqlite::Result<bool> {
    let file: Option<Option<String>> = conn
        .query_row("DELETE FROM entries WHERE id = ?1 RETURNING file_path", [id], |r| r.get(0))
        .optional()?;
    match file {
        None => Ok(false),
        Some(path) => {
            if let Some(rel) = path {
                remove_media(data_dir, &rel);
            }
            Ok(true)
        }
    }
}

/// Marks a local entry to be uploaded (linuxre.md, feature 8: nothing goes to the cloud unless
/// the user sends it). The schema trigger queues its boards too. Returns false when the entry
/// doesn't exist or is already queued or synced.
pub fn queue_upload(conn: &Connection, id: &str) -> rusqlite::Result<bool> {
    Ok(conn.execute(
        "UPDATE entries SET sync_status = 'pending_upload'
          WHERE id = ?1 AND sync_status = 'local_only'",
        [id],
    )? > 0)
}

/// `data_dir/rel`, but only when `rel` is a plain path inside `media/` (never `..` or absolute),
/// so a bad `file_path` row can't make the app read or hand out other files.
pub fn media_path(data_dir: &Path, rel: &str) -> Option<PathBuf> {
    is_media_path(rel).then(|| data_dir.join(rel))
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct Device {
    pub id: String,
    pub name: String,
    /// ios, ipados, macos or linux.
    pub platform: String,
    pub is_current: bool,
}

/// Devices that can appear in the history, this one first.
pub fn list_devices(conn: &Connection) -> rusqlite::Result<Vec<Device>> {
    let mut stmt = conn.prepare_cached(
        "SELECT id, name, platform, is_current FROM devices
          WHERE revoked_at IS NULL
          ORDER BY is_current DESC, name",
    )?;
    let rows = stmt.query_map([], |r| {
        Ok(Device { id: r.get(0)?, name: r.get(1)?, platform: r.get(2)?, is_current: r.get(3)? })
    })?;
    rows.collect()
}

/// Where an entry's full content is, to put it back on the clipboard.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClipSource {
    pub kind: String,
    /// Full inline content (not cut like in search results).
    pub text_content: Option<String>,
    /// Relative to the data dir.
    pub file_path: Option<String>,
    pub file_name: Option<String>,
    pub mime_type: Option<String>,
}

pub fn clip_source(conn: &Connection, id: &str) -> rusqlite::Result<Option<ClipSource>> {
    conn.query_row(
        "SELECT kind, text_content, file_path, file_name, mime_type FROM entries WHERE id = ?1",
        [id],
        |r| {
            Ok(ClipSource {
                kind: r.get(0)?,
                text_content: r.get(1)?,
                file_path: r.get(2)?,
                file_name: r.get(3)?,
                mime_type: r.get(4)?,
            })
        },
    )
    .optional()
}

#[cfg(test)]
mod tests {
    use std::fs;

    use super::*;
    use crate::{
        boards,
        classify::Kind,
        db,
        testutil::{TempDir, add},
    };

    #[test]
    fn delete_removes_row_file_and_board_links() {
        let conn = db::open_in_memory().unwrap();
        let dir = TempDir::new("entries");
        let rel = "media/pic.png";
        fs::write(dir.0.join(rel), b"png").unwrap();
        let pic = add(&conn, Kind::Image, "pic", Some(rel), 1);
        let txt = add(&conn, Kind::Text, "keep", None, 2);
        let b = boards::create(&conn, "B", "#FF0000", 0).unwrap();
        boards::add_entry(&conn, &pic, &b.id, 0).unwrap();

        assert!(delete(&conn, &dir.0, &pic).unwrap());
        assert!(!dir.0.join(rel).exists());
        assert!(!delete(&conn, &dir.0, &pic).unwrap());
        assert_eq!(boards::list(&conn).unwrap()[0].entry_count, 0);
        assert!(clip_source(&conn, &txt).unwrap().is_some());
    }

    #[test]
    fn delete_never_touches_files_outside_media() {
        let conn = db::open_in_memory().unwrap();
        let dir = TempDir::new("entries");
        fs::write(dir.0.join("keep.txt"), b"x").unwrap();
        let e = add(&conn, Kind::File, "evil", Some("media/../keep.txt"), 1);
        assert!(delete(&conn, &dir.0, &e).unwrap());
        assert!(dir.0.join("keep.txt").exists());
    }

    #[test]
    fn queue_upload_once_and_queues_boards() {
        let conn = db::open_in_memory().unwrap();
        let e = add(&conn, Kind::Text, "send me", None, 1);
        let b = boards::create(&conn, "B", "#FF0000", 0).unwrap();
        boards::add_entry(&conn, &e, &b.id, 0).unwrap();

        assert!(queue_upload(&conn, &e).unwrap());
        assert!(!queue_upload(&conn, &e).unwrap());
        assert!(!queue_upload(&conn, "missing").unwrap());
        let (entry, board): (String, String) = conn
            .query_row(
                "SELECT (SELECT sync_status FROM entries), (SELECT sync_status FROM boards)",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!((entry.as_str(), board.as_str()), ("pending_upload", "pending_upload"));
    }

    #[test]
    fn devices_current_first() {
        let conn = db::open_in_memory().unwrap();
        let me = db::current_device(&conn).unwrap();
        conn.execute(
            "INSERT INTO devices (id, name, platform) VALUES ('p', 'Aaa iPhone', 'ios'),
                                                          ('r', 'Old Mac', 'macos')",
            [],
        )
        .unwrap();
        conn.execute("UPDATE devices SET revoked_at = 1 WHERE id = 'r'", []).unwrap();
        let devs = list_devices(&conn).unwrap();
        assert_eq!(devs.iter().map(|d| d.id.as_str()).collect::<Vec<_>>(), [me.as_str(), "p"]);
        assert!(devs[0].is_current && devs[0].platform == "linux");
    }

    #[test]
    fn media_path_only_inside_media() {
        let d = Path::new("/data");
        assert_eq!(media_path(d, "media/a.png"), Some(PathBuf::from("/data/media/a.png")));
        assert_eq!(media_path(d, "media/../etc/passwd"), None);
        assert_eq!(media_path(d, "/etc/passwd"), None);
    }

    #[test]
    fn clip_source_returns_full_text() {
        let conn = db::open_in_memory().unwrap();
        let long = "x".repeat(1000);
        let e = add(&conn, Kind::Text, &long, None, 1);
        let src = clip_source(&conn, &e).unwrap().unwrap();
        assert_eq!(src.text_content.as_deref(), Some(long.as_str()));
        assert_eq!(src.kind, "text");
        assert!(clip_source(&conn, "missing").unwrap().is_none());
    }
}
