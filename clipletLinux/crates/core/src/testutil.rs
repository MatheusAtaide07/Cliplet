//! Helpers shared by the unit tests of several modules.

use rusqlite::Connection;

use crate::{
    classify::Kind,
    db::{self, NewEntry},
};

/// Inserts an entry of `kind` holding `text` inline (or pointing at `file` when set), last used
/// at `used_ms`, on the current device. Returns its id.
pub fn add(conn: &Connection, kind: Kind, text: &str, file: Option<&str>, used_ms: i64) -> String {
    let id = uuid::Uuid::now_v7().to_string();
    let e = NewEntry {
        id: id.clone(),
        device_id: db::current_device(conn).unwrap(),
        kind,
        content_hash: format!("hash-{id}"),
        preview_text: Some(text.into()),
        text_content: file.is_none().then(|| text.to_string()),
        file_path: file.map(str::to_string),
        file_name: None,
        mime_type: None,
        byte_size: text.len() as i64,
    };
    db::insert_entry(conn, &e, used_ms).unwrap();
    id
}

/// A directory under the system temp dir, removed on drop.
pub struct TempDir(pub std::path::PathBuf);

impl TempDir {
    pub fn new(tag: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("cliplet-{tag}-{}", uuid::Uuid::now_v7()));
        std::fs::create_dir_all(dir.join(crate::paths::MEDIA_DIR)).unwrap();
        Self(dir)
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}
