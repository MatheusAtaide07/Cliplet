// How the React UI reads the local database
// ==========================================
// The React page (src/App.jsx) runs inside a webview, a sandboxed browser page. It can't open
// files or SQLite databases by itself. Instead it asks this Rust process for the data:
//
//   1. React calls `invoke("search_entries", { query })` from `@tauri-apps/api/core`
//      (wrapped in src/api.js).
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
//
// Images are shown straight from `media/` through Tauri's asset protocol (`convertFileSrc` on
// the JS side); only that folder is allowed, at startup in `run`.

mod cloud_key;
mod quick;

use std::sync::{Mutex, MutexGuard};

use cliplet_core::{
    boards::{self, Board},
    db, entries,
    entries::Device,
    now_ms, paths, retention,
    search::{self, EntryRow, SearchQuery},
};
use tauri::{Manager, State, WebviewWindowBuilder};
use wl_clipboard_rs::copy::{MimeSource, MimeType, Options, Source};

/// The SQLite connection, shared by all commands. The Mutex is needed because commands can run
/// on several threads, and a rusqlite connection can only be used by one at a time.
struct Db(Mutex<db::Connection>);

impl Db {
    fn lock(&self) -> Result<MutexGuard<'_, db::Connection>, String> {
        self.0.lock().map_err(|e| e.to_string())
    }
}

fn err<E: ToString>(e: E) -> String {
    e.to_string()
}

/// `invoke("db_path")`: which database file the UI is reading.
#[tauri::command]
fn db_path() -> String {
    paths::db_path().display().to_string()
}

/// `invoke("data_dir")`: absolute data folder; `file_path` values are relative to it.
#[tauri::command]
fn data_dir() -> String {
    paths::data_dir().display().to_string()
}

/// `invoke("search_entries", { query })`, where `query` has the optional fields of
/// [`SearchQuery`] (text, kind, board_id, device_id, used_from, used_to). Returns up to 200
/// entries, most recently used first. Errors become a rejected promise on the JS side.
#[tauri::command]
fn search_entries(db: State<Db>, query: SearchQuery) -> Result<Vec<EntryRow>, String> {
    search::search(&*db.lock()?, &query).map_err(err)
}

/// `invoke("list_devices")`: devices that appear in the history, for the device filter.
#[tauri::command]
fn list_devices(db: State<Db>) -> Result<Vec<Device>, String> {
    entries::list_devices(&*db.lock()?).map_err(err)
}

/// `invoke("list_boards")`.
#[tauri::command]
fn list_boards(db: State<Db>) -> Result<Vec<Board>, String> {
    boards::list(&*db.lock()?).map_err(err)
}

/// `invoke("create_board", { name, color })`, color as `#RRGGBB`.
#[tauri::command]
fn create_board(db: State<Db>, name: String, color: String) -> Result<Board, String> {
    boards::create(&*db.lock()?, &name, &color, now_ms()).map_err(err)
}

/// `invoke("update_board", { id, name, color })`.
#[tauri::command]
fn update_board(db: State<Db>, id: String, name: String, color: String) -> Result<Board, String> {
    boards::update(&*db.lock()?, &id, &name, &color, now_ms()).map_err(err)
}

/// `invoke("delete_board", { id })`. The board's entries stay in the history.
#[tauri::command]
fn delete_board(db: State<Db>, id: String) -> Result<bool, String> {
    boards::delete(&*db.lock()?, &id).map_err(err)
}

/// `invoke("add_to_board", { entryId, boardId })`.
#[tauri::command]
fn add_to_board(db: State<Db>, entry_id: String, board_id: String) -> Result<(), String> {
    boards::add_entry(&*db.lock()?, &entry_id, &board_id, now_ms()).map_err(err)
}

/// `invoke("remove_from_board", { entryId, boardId })`.
#[tauri::command]
fn remove_from_board(db: State<Db>, entry_id: String, board_id: String) -> Result<(), String> {
    boards::remove_entry(&*db.lock()?, &entry_id, &board_id).map_err(err)
}

/// `invoke("delete_entry", { id })`: removes the entry and its media file.
#[tauri::command]
fn delete_entry(db: State<Db>, id: String) -> Result<bool, String> {
    entries::delete(&*db.lock()?, &paths::data_dir(), &id).map_err(err)
}

/// `invoke("queue_upload", { id })`: the user chose to send this entry to the cloud. It is only
/// marked `pending_upload` here; the sync worker that uploads it doesn't exist yet.
#[tauri::command]
fn queue_upload(db: State<Db>, id: String) -> Result<bool, String> {
    entries::queue_upload(&*db.lock()?, &id).map_err(err)
}

/// The clipboard offer for an entry: the exact stored bytes, so when the daemon sees the copy
/// its hash matches the existing row and it only touches it instead of saving a duplicate.
fn clip_mime_source(conn: &db::Connection, id: &str) -> Result<MimeSource, String> {
    let src = entries::clip_source(conn, id)
        .map_err(err)?
        .ok_or("this entry no longer exists")?;
    let data_dir = paths::data_dir();

    Ok(match (&src.text_content, &src.file_path) {
        (Some(text), _) => MimeSource {
            source: Source::Bytes(text.as_bytes().into()),
            mime_type: MimeType::Text,
        },
        (None, Some(rel)) => {
            let path = entries::media_path(&data_dir, rel).ok_or("invalid media path")?;
            if src.kind == "file" {
                // Offered as a file, like a file manager copy, so it can be pasted as one.
                let url = url::Url::from_file_path(&path).map_err(|_| "invalid media path")?;
                MimeSource {
                    source: Source::Bytes(format!("{url}\r\n").into_bytes().into()),
                    mime_type: MimeType::Specific("text/uri-list".into()),
                }
            } else {
                let bytes = std::fs::read(&path)
                    .map_err(|e| format!("cannot read {}: {e}", path.display()))?;
                let mime_type = match (src.kind.as_str(), &src.mime_type) {
                    ("text" | "link" | "color", _) => MimeType::Text,
                    (_, Some(m)) => MimeType::Specific(m.clone()),
                    (_, None) => MimeType::Specific("application/octet-stream".into()),
                };
                MimeSource { source: Source::Bytes(bytes.into()), mime_type }
            }
        }
        (None, None) => return Err("this entry has no content on this device".into()),
    })
}

/// `invoke("copy_entry", { id })`: puts an entry back on the clipboard and moves it to the top.
///
/// Uses the data-control protocol (like the daemon), so it works on the same compositors;
/// wl-clipboard-rs keeps serving the data from a background thread until something else is
/// copied (or the app exits).
#[tauri::command]
fn copy_entry(db: State<Db>, id: String) -> Result<(), String> {
    let source = clip_mime_source(&*db.lock()?, &id)?;
    Options::new()
        .copy_multi(vec![source])
        .map_err(|e| format!("cannot set the clipboard: {e}"))?;
    db::touch(&*db.lock()?, &id, now_ms()).map_err(err)
}

/// `invoke("get_retention_days")`: after how many days without use an entry is deleted.
/// 0 means never.
#[tauri::command]
fn get_retention_days(db: State<Db>) -> Result<i64, String> {
    Ok(retention::retention_days(&*db.lock()?))
}

/// `invoke("set_retention_days", { days })`, with 7, 15, 30 or 0 (never).
/// Saves the setting and deletes what is already past the new limit right away (the daemon's
/// timer would only get to it within the hour). Returns how many entries were deleted.
#[tauri::command]
fn set_retention_days(db: State<Db>, days: i64) -> Result<usize, String> {
    let mut conn = db.lock()?;
    retention::set_retention_days(&conn, days).map_err(err)?;
    retention::purge_expired(&mut conn, &paths::data_dir(), now_ms()).map_err(err)
}

/// Runs a secret-store call on a worker thread: it talks to D-Bus and may wait for the user to
/// unlock KWallet / GNOME Keyring, which must not freeze the window.
async fn off_main<T: Send + 'static, E: From<String> + Send + 'static>(
    f: impl FnOnce() -> Result<T, E> + Send + 'static,
) -> Result<T, E> {
    tauri::async_runtime::spawn_blocking(f).await.map_err(|e| E::from(err(e)))?
}

/// `invoke("cloud_key_status")`: whether a cloud API key is saved (never the key itself).
#[tauri::command]
async fn cloud_key_status() -> Result<cloud_key::KeyStatus, String> {
    off_main(cloud_key::status).await
}

/// `invoke("set_cloud_key", { key, allowFile })`: saves the key in the system keyring. With no
/// keyring it fails with `{ code: "keyring_unavailable" }`, unless `allowFile` (the user agreed
/// to a private file instead).
#[tauri::command]
async fn set_cloud_key(
    key: String,
    allow_file: bool,
) -> Result<cloud_key::KeyStatus, cloud_key::SaveError> {
    off_main(move || cloud_key::save(&key, allow_file)).await
}

/// `invoke("remove_cloud_key")`.
#[tauri::command]
async fn remove_cloud_key() -> Result<cloud_key::KeyStatus, String> {
    off_main(cloud_key::remove).await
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
        .setup(|app| {
            // `cliplet --quick` (bound to a global shortcut in the desktop settings) opens only
            // the small "last 5 entries" panel; plain `cliplet` opens the main window.
            if std::env::args().skip(1).any(|a| a == "--quick") {
                quick::open(app.handle())?;
            } else {
                let config = app
                    .config()
                    .app
                    .windows
                    .iter()
                    .find(|w| w.label == "main")
                    .ok_or("no \"main\" window in tauri.conf.json")?
                    .clone();
                WebviewWindowBuilder::from_config(app.handle(), &config)?.build()?;
            }
            // The asset protocol may only read the media folder. Set here rather than in
            // tauri.conf.json so it follows `$XDG_DATA_HOME`.
            match paths::media_dir() {
                Ok(dir) => app.asset_protocol_scope().allow_directory(dir, false)?,
                Err(e) => eprintln!("image previews disabled, no media folder: {e}"),
            }
            Ok(())
        })
        // Only the functions listed here can be called from JS with `invoke`.
        .invoke_handler(tauri::generate_handler![
            db_path,
            data_dir,
            search_entries,
            list_devices,
            list_boards,
            create_board,
            update_board,
            delete_board,
            add_to_board,
            remove_from_board,
            delete_entry,
            queue_upload,
            copy_entry,
            quick::quick_pick,
            quick::quick_close,
            get_retention_days,
            set_retention_days,
            cloud_key_status,
            set_cloud_key,
            remove_cloud_key
        ])
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}
