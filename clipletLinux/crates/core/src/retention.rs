//! Automatic history cleanup: entries not used for `settings.retention_days` days are deleted,
//! together with their file in `media/`.
//!
//! The capture daemon runs [`purge_expired`] on a timer; the app runs it at startup and right
//! after the user changes the setting.

use std::{
    fs, io,
    path::{Component, Path},
};

use rusqlite::{Connection, TransactionBehavior, params};

use crate::{db::setting_i64, paths::MEDIA_DIR};

/// Values the user can pick, in days. 0 = never delete.
pub const ALLOWED_DAYS: [i64; 4] = [0, 7, 15, 30];
pub const DEFAULT_DAYS: i64 = 30;

const DAY_MS: i64 = 24 * 60 * 60 * 1000;

pub type Error = Box<dyn std::error::Error + Send + Sync>;

/// Current setting, in days (0 = never delete).
pub fn retention_days(conn: &Connection) -> i64 {
    setting_i64(conn, "retention_days", DEFAULT_DAYS)
}

/// Saves the setting. Only the values in [`ALLOWED_DAYS`] are accepted.
pub fn set_retention_days(conn: &Connection, days: i64) -> Result<(), Error> {
    if !ALLOWED_DAYS.contains(&days) {
        return Err(format!("retention must be one of {ALLOWED_DAYS:?} days, got {days}").into());
    }
    conn.execute(
        "INSERT INTO settings (key, value) VALUES ('retention_days', ?1)
         ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        [days.to_string()],
    )?;
    Ok(())
}

/// Deletes every entry whose `last_used_at` is more than `retention_days` before `now_ms`, and
/// its media file. Entries in a board are kept while `keep_board_entries` is 1. Only
/// `local_only` entries are touched: what expiry means for cloud entries is up to the sync code.
///
/// Rows are deleted first and files after the commit, so the database never points at a
/// missing file; an unlink that fails just leaves an orphan file behind.
///
/// Returns how many entries were deleted.
pub fn purge_expired(conn: &mut Connection, data_dir: &Path, now_ms: i64) -> rusqlite::Result<usize> {
    let days = retention_days(conn);
    if days <= 0 {
        return Ok(0);
    }
    let cutoff = now_ms.saturating_sub(days.saturating_mul(DAY_MS));
    let keep_boards = setting_i64(conn, "keep_board_entries", 1) != 0;

    // IMMEDIATE, like the daemon's dedup check + insert, so the two can't interleave.
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let files: Vec<Option<String>> = {
        let mut stmt = tx.prepare(
            "DELETE FROM entries
              WHERE last_used_at < ?1
                AND sync_status = 'local_only'
                AND (?2 = 0 OR NOT EXISTS
                       (SELECT 1 FROM entry_boards eb WHERE eb.entry_id = entries.id))
          RETURNING file_path",
        )?;
        stmt.query_map(params![cutoff, keep_boards], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?
    };
    tx.commit()?;

    for rel in files.iter().flatten() {
        remove_media(data_dir, rel);
    }
    Ok(files.len())
}

/// Removes `data_dir/rel`, but only if `rel` is a plain relative path inside `media/`.
pub(crate) fn remove_media(data_dir: &Path, rel: &str) {
    if !is_media_path(rel) {
        eprintln!("not deleting {rel:?}: not inside {MEDIA_DIR}/");
        return;
    }
    match fs::remove_file(data_dir.join(rel)) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(e) => eprintln!("cannot delete {rel}: {e}"),
    }
}

/// `media/<something>` with only normal components (no `..`, no root, no `.`).
pub(crate) fn is_media_path(rel: &str) -> bool {
    let path = Path::new(rel);
    let mut parts = path.components();
    parts.next() == Some(Component::Normal(MEDIA_DIR.as_ref()))
        && parts.clone().next().is_some()
        && parts.all(|c| matches!(c, Component::Normal(_)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        classify::Kind,
        db::{self, NewEntry},
    };

    const NOW: i64 = 100 * DAY_MS;

    struct TempDir(std::path::PathBuf);

    impl TempDir {
        fn new() -> Self {
            let dir = std::env::temp_dir().join(format!("cliplet-retention-{}", uuid::Uuid::now_v7()));
            fs::create_dir_all(dir.join(MEDIA_DIR)).unwrap();
            Self(dir)
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    /// Inserts a text entry (or a file entry when `file` is set) last used at `used_ms`.
    fn add(conn: &Connection, used_ms: i64, text: &str, file: Option<&str>) -> String {
        let id = uuid::Uuid::now_v7().to_string();
        let e = NewEntry {
            id: id.clone(),
            device_id: db::current_device(conn).unwrap(),
            kind: if file.is_some() { Kind::Image } else { Kind::Text },
            content_hash: format!("hash-{id}"),
            preview_text: Some(text.into()),
            text_content: file.is_none().then(|| text.to_string()),
            file_path: file.map(str::to_string),
            file_name: None,
            mime_type: None,
            byte_size: 1,
        };
        db::insert_entry(conn, &e, used_ms).unwrap();
        id
    }

    fn ids(conn: &Connection) -> Vec<String> {
        let mut stmt = conn.prepare("SELECT id FROM entries ORDER BY seq").unwrap();
        stmt.query_map([], |r| r.get(0)).unwrap().map(Result::unwrap).collect()
    }

    fn add_to_board(conn: &Connection, entry_id: &str) {
        conn.execute(
            "INSERT OR IGNORE INTO boards (id, name, color, created_at, updated_at)
             VALUES ('b1', 'Board', '#ff0000', 0, 0)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO entry_boards (entry_id, board_id, added_at) VALUES (?1, 'b1', 0)",
            [entry_id],
        )
        .unwrap();
    }

    #[test]
    fn deletes_old_keeps_recent() {
        let mut conn = db::open_in_memory().unwrap();
        let dir = TempDir::new();
        set_retention_days(&conn, 7).unwrap();
        let old = add(&conn, NOW - 7 * DAY_MS - 1, "old", None);
        let edge = add(&conn, NOW - 7 * DAY_MS, "edge", None);
        let fresh = add(&conn, NOW - DAY_MS, "fresh", None);

        assert_eq!(purge_expired(&mut conn, &dir.0, NOW).unwrap(), 1);
        let left = ids(&conn);
        assert!(!left.contains(&old));
        assert_eq!(left, vec![edge, fresh]);
    }

    #[test]
    fn deletes_media_file() {
        let mut conn = db::open_in_memory().unwrap();
        let dir = TempDir::new();
        let rel = "media/pic.png";
        fs::write(dir.0.join(rel), b"png").unwrap();
        add(&conn, 0, "pic", Some(rel));
        // Row whose file is already gone: still deleted, no error.
        add(&conn, 0, "gone", Some("media/missing.png"));

        assert_eq!(purge_expired(&mut conn, &dir.0, NOW).unwrap(), 2);
        assert!(!dir.0.join(rel).exists());
        assert!(ids(&conn).is_empty());
    }

    #[test]
    fn never_deletes_with_zero() {
        let mut conn = db::open_in_memory().unwrap();
        let dir = TempDir::new();
        set_retention_days(&conn, 0).unwrap();
        add(&conn, 0, "ancient", None);
        assert_eq!(purge_expired(&mut conn, &dir.0, NOW).unwrap(), 0);
        assert_eq!(ids(&conn).len(), 1);
    }

    #[test]
    fn board_entries_kept_unless_disabled() {
        let mut conn = db::open_in_memory().unwrap();
        let dir = TempDir::new();
        let pinned = add(&conn, 0, "pinned", None);
        add_to_board(&conn, &pinned);
        add(&conn, 0, "loose", None);

        assert_eq!(purge_expired(&mut conn, &dir.0, NOW).unwrap(), 1);
        assert_eq!(ids(&conn), vec![pinned]);

        conn.execute("UPDATE settings SET value = '0' WHERE key = 'keep_board_entries'", [])
            .unwrap();
        assert_eq!(purge_expired(&mut conn, &dir.0, NOW).unwrap(), 1);
        assert!(ids(&conn).is_empty());
        let links: i64 = conn.query_row("SELECT count(*) FROM entry_boards", [], |r| r.get(0)).unwrap();
        assert_eq!(links, 0);
    }

    #[test]
    fn search_index_is_cleaned() {
        let mut conn = db::open_in_memory().unwrap();
        let dir = TempDir::new();
        add(&conn, 0, "needle", None);
        purge_expired(&mut conn, &dir.0, NOW).unwrap();
        let n: i64 = conn
            .query_row("SELECT count(*) FROM entries_fts WHERE entries_fts MATCH 'needle'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(n, 0);
    }

    #[test]
    fn setting_values() {
        let conn = db::open_in_memory().unwrap();
        assert_eq!(retention_days(&conn), 30);
        for d in ALLOWED_DAYS {
            set_retention_days(&conn, d).unwrap();
            assert_eq!(retention_days(&conn), d);
        }
        assert!(set_retention_days(&conn, 10).is_err());
        assert!(set_retention_days(&conn, -1).is_err());
        assert_eq!(retention_days(&conn), 30);
    }

    #[test]
    fn only_media_paths_are_unlinked() {
        let dir = TempDir::new();
        let outside = dir.0.join("keep.txt");
        fs::write(&outside, b"x").unwrap();
        for bad in ["keep.txt", "../keep.txt", "media/../keep.txt", "/etc/hostname", "media", "./media/x"] {
            assert!(!is_media_path(bad), "{bad}");
        }
        assert!(is_media_path("media/abc.png"));
        remove_media(&dir.0, "media/../keep.txt");
        remove_media(&dir.0, "keep.txt");
        assert!(outside.exists());
    }
}
