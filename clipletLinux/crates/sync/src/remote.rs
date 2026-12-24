//! What the sync engine needs from the cloud, independent of how it is reached. [`Supabase`]
//! implements it over HTTP; the tests use an in-memory fake with the same rules as setup.sql.
//!
//! [`Supabase`]: crate::supabase::Supabase

use std::{fmt, io::Write, path::Path};

use serde::{Deserialize, Serialize};

/// A row of `cliplet_devices`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RemoteDevice {
    pub id: String,
    pub name: String,
    pub platform: String,
    /// Set by the server (or another device): never sent in an upsert.
    #[serde(default, skip_serializing)]
    pub revoked_at: Option<i64>,
    #[serde(default, skip_serializing)]
    pub server_seq: i64,
}

/// A row of `cliplet_boards`. `deleted_at` set means deleted.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RemoteBoard {
    pub id: String,
    pub name: String,
    pub color: String,
    pub position: f64,
    pub created_at: i64,
    pub updated_at: i64,
    #[serde(default)]
    pub deleted_at: Option<i64>,
    #[serde(default, skip_serializing)]
    pub server_seq: i64,
}

/// A row of `cliplet_entries`. Exactly one of `text_content` / `storage_path` is set, except on
/// deleted rows, which keep no content.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RemoteEntry {
    pub id: String,
    pub device_id: String,
    pub kind: String,
    pub source: String,
    pub created_at: i64,
    pub last_used_at: i64,
    pub content_hash: String,
    pub preview_text: Option<String>,
    pub text_content: Option<String>,
    /// Object name in the `cliplet-media` bucket.
    pub storage_path: Option<String>,
    pub file_name: Option<String>,
    pub mime_type: Option<String>,
    pub byte_size: i64,
    #[serde(default)]
    pub board_ids: Vec<String>,
    #[serde(default)]
    pub deleted_at: Option<i64>,
    #[serde(default, skip_serializing)]
    pub server_seq: i64,
}

/// The fields of an entry that change after it is uploaded.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct EntryPatch {
    pub last_used_at: i64,
    pub board_ids: Vec<String>,
}

/// Why a call to the cloud failed, sorted by what the engine does about it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RemoteError {
    /// Couldn't reach the server, timed out, or it failed (5xx, 429): try again later.
    Network(String),
    /// The key was refused. Nothing works until the user fixes it.
    Auth(String),
    /// The project isn't set up for Cliplet (tables or bucket missing): run setup.sql.
    Setup(String),
    /// This one request was refused (bad data, file too large...). Only the item it was about
    /// is marked as failed; the rest of the sync goes on.
    Rejected(String),
}

impl RemoteError {
    pub fn message(&self) -> &str {
        match self {
            RemoteError::Network(m)
            | RemoteError::Auth(m)
            | RemoteError::Setup(m)
            | RemoteError::Rejected(m) => m,
        }
    }
}

impl fmt::Display for RemoteError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.message())
    }
}

impl std::error::Error for RemoteError {}

pub type RemoteResult<T> = Result<T, RemoteError>;

pub trait Remote {
    /// Fails with [`RemoteError::Setup`] when the tables or the bucket are missing.
    fn check_setup(&self) -> RemoteResult<()>;

    /// Inserts or updates a device; returns the row as stored (with `revoked_at`).
    fn upsert_device(&self, device: &RemoteDevice) -> RemoteResult<RemoteDevice>;
    fn get_device(&self, id: &str) -> RemoteResult<Option<RemoteDevice>>;
    /// Inserts or updates a board (a tombstone too); returns the row as stored.
    fn upsert_board(&self, board: &RemoteBoard) -> RemoteResult<RemoteBoard>;
    /// Inserts or updates an entry; returns the row as stored, which may be a tombstone if
    /// another device deleted it first.
    fn upsert_entry(&self, entry: &RemoteEntry) -> RemoteResult<RemoteEntry>;
    /// Changes an uploaded entry. `None` when there is no such row.
    fn patch_entry(&self, id: &str, patch: &EntryPatch) -> RemoteResult<Option<RemoteEntry>>;
    /// Marks an entry deleted. `None` when there is no such row.
    fn delete_entry(&self, id: &str, deleted_at: i64) -> RemoteResult<Option<RemoteEntry>>;

    /// Rows with `server_seq > after`, in `server_seq` order, at most `limit`.
    fn devices_since(&self, after: i64, limit: usize) -> RemoteResult<Vec<RemoteDevice>>;
    fn boards_since(&self, after: i64, limit: usize) -> RemoteResult<Vec<RemoteBoard>>;
    fn entries_since(&self, after: i64, limit: usize) -> RemoteResult<Vec<RemoteEntry>>;

    /// Uploads a file to the bucket, replacing any object with that name.
    fn put_object(&self, name: &str, file: &Path, mime_type: &str) -> RemoteResult<()>;
    /// Streams an object into `out`. [`RemoteError::Rejected`] when it doesn't exist.
    fn get_object(&self, name: &str, out: &mut dyn Write) -> RemoteResult<()>;
    /// Deleting an object that isn't there succeeds.
    fn delete_object(&self, name: &str) -> RemoteResult<()>;
}
