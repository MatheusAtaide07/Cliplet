// How the React UI reads the local database
// ==========================================
// The React page (src/App.jsx) runs inside a webview, a sandboxed browser page. It can't open
// files or SQLite databases by itself. Instead it asks this Rust process for the data:
//
//   1. React calls `invoke("list_entries", { kind: "image" })` from `@tauri-apps/api/core`.
//   2. Tauri sends that call over its IPC bridge to the Rust function with the same name below,
//      marked `#[tauri::command]`. The JS argument names become the Rust parameter names.
//   3. That function queries the SQLite file (`~/.local/share/cliplet/cliplet.db`, the same file
//      the capture daemon writes) through `cliplet-core`, the crate the daemon also uses.
//   4. The rows it returns are serialized to JSON by serde, and `invoke` resolves with them as
//      plain JavaScript objects.
//
// The connection is opened once at startup and kept in Tauri's managed state (`Db`). Commands
// get it through the `State<Db>` parameter. Both processes open the file in WAL mode, so the
// app can read while the daemon is writing.

use std::sync::Mutex;

use cliplet_core::{db, now_ms, paths, retention};
use serde::Serialize;
use tauri::State;

/// The SQLite connection, shared by all commands. The Mutex is needed because commands can run
/// on several threads, and a rusqlite connection can only be used by one at a time.
struct Db(Mutex<db::Connection>);

/// One row of `entries`, as React receives it (field names stay snake_case in JS).
#[derive(Serialize)]
struct EntryRow {
    id: String,
    kind: String,
    preview_text: Option<String>,
    /// Inline content, cut to 300 characters to keep the IPC message small.
    text_content: Option<String>,
    /// Relative to the data dir, e.g. `media/<id>.png`.
    file_path: Option<String>,
    file_name: Option<String>,
    mime_type: Option<String>,
    byte_size: i64,
    created_at: i64,
    last_used_at: i64,
}

/// Called from React as `invoke("db_path")`; shows which database file the UI is reading.
#[tauri::command]
fn db_path() -> String {
    paths::db_path().display().to_string()
}

/// Called from React as `invoke("list_entries", { kind })`. `kind` is null for "all types", or
/// one of text, image, color, file, link, unknown. Returns up to 200 entries, most recently
/// used first. Errors become a rejected promise on the JS side.
#[tauri::command]
fn list_entries(db: State<Db>, kind: Option<String>) -> Result<Vec<EntryRow>, String> {
    let conn = db.0.lock().map_err(|e| e.to_string())?;
    let mut stmt = conn
        .prepare(
            "SELECT id, kind, preview_text, substr(text_content, 1, 300), file_path, file_name,
                    mime_type, byte_size, created_at, last_used_at
               FROM entries
              WHERE (?1 IS NULL OR kind = ?1)   -- null = no type filter
              ORDER BY last_used_at DESC
              LIMIT 200",
        )
        .map_err(|e| e.to_string())?;
    let rows = stmt
        .query_map([kind], |r| {
            Ok(EntryRow {
                id: r.get(0)?,
                kind: r.get(1)?,
                preview_text: r.get(2)?,
                text_content: r.get(3)?,
                file_path: r.get(4)?,
                file_name: r.get(5)?,
                mime_type: r.get(6)?,
                byte_size: r.get(7)?,
                created_at: r.get(8)?,
                last_used_at: r.get(9)?,
            })
        })
        .map_err(|e| e.to_string())?;
    rows.collect::<Result<_, _>>().map_err(|e| e.to_string())
}

/// Called from React as `invoke("get_retention_days")`: after how many days without use an
/// entry is deleted. 0 means never.
#[tauri::command]
fn get_retention_days(db: State<Db>) -> Result<i64, String> {
    let conn = db.0.lock().map_err(|e| e.to_string())?;
    Ok(retention::retention_days(&conn))
}

/// Called from React as `invoke("set_retention_days", { days })`, with 7, 15, 30 or 0 (never).
/// Saves the setting and deletes what is already past the new limit right away (the daemon's
/// timer would only get to it within the hour). Returns how many entries were deleted.
#[tauri::command]
fn set_retention_days(db: State<Db>, days: i64) -> Result<usize, String> {
    let mut conn = db.0.lock().map_err(|e| e.to_string())?;
    retention::set_retention_days(&conn, days).map_err(|e| e.to_string())?;
    retention::purge_expired(&mut conn, &paths::data_dir(), now_ms()).map_err(|e| e.to_string())
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    // Opens the same database the daemon uses, creating it (and its schema) if the daemon
    // hasn't run yet.
    let mut conn = db::open(&paths::db_path()).expect("cannot open the cliplet database");
    // Also clean up here, in case the daemon isn't running.
    if let Err(e) = retention::purge_expired(&mut conn, &paths::data_dir(), now_ms()) {
        eprintln!("failed to purge expired entries: {e}");
    }

    tauri::Builder::default()
        .plugin(tauri_plugin_opener::init())
        // Makes the connection available to commands as `State<Db>`.
        .manage(Db(Mutex::new(conn)))
        // Only the functions listed here can be called from JS with `invoke`.
        .invoke_handler(tauri::generate_handler![
            db_path,
            list_entries,
            get_retention_days,
            set_retention_days
        ])
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}
