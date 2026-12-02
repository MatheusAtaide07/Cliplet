use std::{io, path::PathBuf};

/// App id from `src-tauri/tauri.conf.json`; the data folder is named after it.
pub const APP_ID: &str = "cliplet";
pub const DB_FILE: &str = "cliplet.db";
pub const MEDIA_DIR: &str = "media";
/// Cloud API key file in [`config_dir`], used only when there is no system keyring.
pub const CLOUD_KEY_FILE: &str = "cloud-api-key";

/// Fixed location of the local data: `$XDG_DATA_HOME/cliplet` (normally
/// `~/.local/share/cliplet`). It can't be changed; the app and the daemon create it, with the
/// database inside, the first time they run.
pub fn data_dir() -> PathBuf {
    dirs::data_dir()
        .unwrap_or_else(|| PathBuf::from(".local/share"))
        .join(APP_ID)
}

/// `$XDG_CONFIG_HOME/cliplet` (normally `~/.config/cliplet`). Not created here.
pub fn config_dir() -> PathBuf {
    dirs::config_dir()
        .unwrap_or_else(|| PathBuf::from(".config"))
        .join(APP_ID)
}

pub fn db_path() -> PathBuf {
    data_dir().join(DB_FILE)
}

/// Folder for content stored as files (`entries.file_path` is relative to [`data_dir`]).
/// Created if missing.
pub fn media_dir() -> io::Result<PathBuf> {
    let dir = data_dir().join(MEDIA_DIR);
    std::fs::create_dir_all(&dir)?;
    Ok(dir)
}
