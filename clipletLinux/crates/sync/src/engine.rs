//! One sync pass between the local SQLite database and the cloud.
//!
//! Order of a pass ([`Engine::sync`]):
//! 1. once per engine: check the project is set up, register this device;
//! 2. push boards (new, edited, deleted);
//! 3. push entry deletes, then first uploads (`pending_upload`), then changes to uploaded entries
//!    (`last_used_at`, board list: `dirty`);
//! 4. pull devices, boards and entries changed since the last pass (`sync_state` cursors);
//! 5. download the files of entries received from other devices (`pending_download`).
//!
//! No transaction is held across a network call. What the user does meanwhile (delete, edit a
//! board, add to a board) is detected when the result is written back, by comparing with what
//! was sent.
//!
//! Errors: [`RemoteError::Rejected`] concerns one item, which gets `sync_error` and is skipped
//! until the user retries; any other error stops the pass and is returned.

use std::{
    collections::HashSet,
    fs::{self, File},
    io::{self, Write},
    path::{Path, PathBuf},
};

use cliplet_core::{
    db::{self, Connection, OptionalExtension, TransactionBehavior, params},
    entries::media_path,
    hash::ContentHasher,
    now_ms,
    paths::MEDIA_DIR,
};
use serde::Serialize;

use crate::remote::{EntryPatch, Remote, RemoteBoard, RemoteDevice, RemoteEntry, RemoteError, RemoteResult};

/// Rows asked for per request when pulling.
pub const PAGE: usize = 100;
/// Files received from other devices up to this size are downloaded right away; larger ones
/// wait until the user asks (`remote_only`).
pub const AUTO_DOWNLOAD_MAX: i64 = 25 * 1024 * 1024;
/// Downloads per pass, so a big backlog doesn't hold up pushing and pulling.
const DOWNLOADS_PER_PASS: i64 = 20;
/// Prefix of partial downloads in `media/` (not the daemon's `.tmp-`, which it deletes at start).
const DL_PREFIX: &str = ".dl-";

/// What a pass did, for the status shown in Settings.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize)]
pub struct Report {
    pub uploaded: usize,
    pub updated: usize,
    pub deleted: usize,
    pub received: usize,
    pub downloaded: usize,
    /// Items that got a `sync_error` in this pass.
    pub failed: usize,
}

/// How much is waiting, for the status shown in Settings.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize)]
pub struct Counts {
    pub pending_uploads: i64,
    pub pending_downloads: i64,
    pub failed: i64,
}

pub fn counts(conn: &Connection) -> db::Result<Counts> {
    conn.query_row(
        "SELECT
           count(*) FILTER (WHERE sync_status = 'pending_upload' AND sync_error IS NULL),
           count(*) FILTER (WHERE sync_status = 'pending_download' AND sync_error IS NULL),
           count(*) FILTER (WHERE sync_error IS NOT NULL)
         FROM entries",
        [],
        |r| Ok(Counts { pending_uploads: r.get(0)?, pending_downloads: r.get(1)?, failed: r.get(2)? }),
    )
}

pub struct Engine<R: Remote> {
    conn: Connection,
    data_dir: PathBuf,
    remote: R,
    /// The project this engine talks to; a different one than last time resets the sync state.
    project: String,
    device_id: String,
    /// Setup checked and this device registered.
    ready: bool,
    /// Devices known to exist in the cloud (entries can only reference those).
    remote_devices: HashSet<String>,
}

/// One-item failures become `Err(message)`; everything else stops the pass.
fn item<T>(r: RemoteResult<T>) -> RemoteResult<Result<T, String>> {
    match r {
        Ok(v) => Ok(Ok(v)),
        Err(RemoteError::Rejected(m)) => Ok(Err(m)),
        Err(e) => Err(e),
    }
}

fn local(e: db::Error) -> RemoteError {
    // A local database failure isn't the network's fault, but it also stops the pass and is
    // shown the same way; it is retried with the same backoff.
    RemoteError::Network(format!("local database error: {e}"))
}

trait Local<T> {
    fn local(self) -> RemoteResult<T>;
}

impl<T> Local<T> for db::Result<T> {
    fn local(self) -> RemoteResult<T> {
        self.map_err(local)
    }
}

impl<R: Remote> Engine<R> {
    /// `project` identifies the cloud (its URL): switching to another one makes everything that
    /// was synced local again, since none of it exists there.
    pub fn new(conn: Connection, data_dir: PathBuf, remote: R, project: &str) -> RemoteResult<Self> {
        let device_id = db::current_device(&conn).local()?;
        remove_partial_downloads(&data_dir);
        let mut engine = Engine {
            conn,
            data_dir,
            remote,
            project: project.to_string(),
            device_id,
            ready: false,
            remote_devices: HashSet::new(),
        };
        engine.switch_project_if_needed()?;
        Ok(engine)
    }

    pub fn connection(&self) -> &Connection {
        &self.conn
    }

    /// A full pass. `retry_failed` first clears the errors of failed items so they are tried
    /// again (the user pressed Sync now).
    pub fn sync(&mut self, retry_failed: bool) -> RemoteResult<Report> {
        if retry_failed {
            self.conn
                .execute_batch(
                    "UPDATE entries SET sync_status = 'pending_download'
                      WHERE sync_status = 'remote_only' AND sync_error IS NOT NULL
                        AND remote_path IS NOT NULL;
                     UPDATE entries SET sync_error = NULL WHERE sync_error IS NOT NULL;",
                )
                .local()?;
        }
        let mut report = Report::default();
        let result = self.pass(&mut report);
        if matches!(result, Err(RemoteError::Auth(_) | RemoteError::Setup(_))) {
            // Fixing it may mean a new key or running setup.sql: check again next time.
            self.ready = false;
        }
        result.map(|()| report)
    }

    fn pass(&mut self, report: &mut Report) -> RemoteResult<()> {
        if !self.ready {
            self.remote.check_setup()?;
            self.register_device()?;
            self.ready = true;
        }
        self.push_boards(report)?;
        self.push_entry_deletes(report)?;
        self.push_uploads(report)?;
        self.push_changes(report)?;
        self.pull_devices()?;
        self.pull_boards()?;
        self.pull_entries(report)?;
        self.download(report)?;
        set_state(&self.conn, "last_pull_at", &now_ms().to_string()).local()?;
        Ok(())
    }

    // ---- Project and device ------------------------------------------------------------------

    fn switch_project_if_needed(&mut self) -> RemoteResult<()> {
        let previous = get_state(&self.conn, "project").local()?;
        if previous.as_deref() == Some(self.project.as_str()) {
            return Ok(());
        }
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).local()?;
        let mut files = Vec::new();
        if previous.is_some() {
            // Content from the old project that isn't here goes; content that is stays, local.
            {
                let mut stmt = tx
                    .prepare(
                        "DELETE FROM entries
                          WHERE sync_status IN ('remote_only','pending_download','pending_remote_delete')
                      RETURNING file_path",
                    )
                    .local()?;
                let rows = stmt.query_map([], |r| r.get::<_, Option<String>>(0)).local()?;
                for f in rows {
                    files.extend(f.local()?);
                }
            }
            tx.execute_batch(
                "UPDATE entries SET sync_status = 'local_only', dirty = 0, remote_seq = NULL,
                        remote_last_used_at = NULL, remote_path = NULL, sync_error = NULL
                  WHERE sync_status IN ('pending_upload','synced');
                 DELETE FROM boards WHERE sync_status = 'pending_remote_delete';
                 UPDATE boards SET sync_status = 'local_only', dirty = 0, remote_seq = NULL;
                 UPDATE devices SET remote_seq = NULL;
                 DELETE FROM sync_state;",
            )
            .local()?;
        }
        set_state(&tx, "project", &self.project).local()?;
        tx.commit().local()?;
        for rel in files {
            remove_file(&self.data_dir, &rel);
        }
        Ok(())
    }

    fn register_device(&mut self) -> RemoteResult<()> {
        let device = local_device(&self.conn, &self.device_id).local()?;
        let stored = self.remote.upsert_device(&device).map_err(|e| match e {
            RemoteError::Rejected(m) => RemoteError::Setup(format!("cannot register this device: {m}")),
            e => e,
        })?;
        check_not_revoked(&stored)?;
        self.remote_devices.insert(self.device_id.clone());
        Ok(())
    }

    /// Makes sure an entry's device exists in the cloud before the entry is uploaded.
    fn ensure_remote_device(&mut self, id: &str) -> RemoteResult<()> {
        if self.remote_devices.contains(id) {
            return Ok(());
        }
        let device = local_device(&self.conn, id).local()?;
        self.remote.upsert_device(&device)?;
        self.remote_devices.insert(id.to_string());
        Ok(())
    }

    // ---- Push ----------------------------------------------------------------------------------

    fn push_boards(&mut self, report: &mut Report) -> RemoteResult<()> {
        let boards = boards_to_push(&self.conn, None).local()?;
        for (board, status) in boards {
            self.push_board(board, &status, report)?;
        }
        Ok(())
    }

    /// Pushes the boards in `ids` that aren't in the cloud yet (or have changes), so an entry
    /// never names a board other computers can't find. Returns false when one couldn't go.
    fn push_boards_first(&mut self, ids: &[String], report: &mut Report) -> RemoteResult<bool> {
        let mut ok = true;
        for (board, status) in boards_to_push(&self.conn, Some(ids)).local()? {
            ok &= self.push_board(board, &status, report)?;
        }
        Ok(ok)
    }

    /// Returns false when the cloud refused it.
    fn push_board(&mut self, mut board: RemoteBoard, status: &str, report: &mut Report) -> RemoteResult<bool> {
        if status == "pending_remote_delete" {
            board.deleted_at = Some(now_ms());
            return match item(self.remote.upsert_board(&board))? {
                Ok(_) => {
                    self.conn
                        .execute(
                            "DELETE FROM boards WHERE id = ?1 AND sync_status = 'pending_remote_delete'",
                            [&board.id],
                        )
                        .local()?;
                    report.deleted += 1;
                    Ok(true)
                }
                Err(m) => {
                    eprintln!("cloud sync: cannot delete board {}: {m}", board.id);
                    report.failed += 1;
                    Ok(false)
                }
            };
        }
        let stored = match item(self.remote.upsert_board(&board))? {
            Ok(s) => s,
            Err(m) => {
                eprintln!("cloud sync: cannot upload board {}: {m}", board.id);
                report.failed += 1;
                return Ok(false);
            }
        };
        if stored.deleted_at.is_some() {
            // Another device deleted it first: that wins.
            delete_board_locally(&mut self.conn, &board.id).local()?;
            return Ok(true);
        }
        // Edited while uploading: stays dirty so the new values go next time.
        let n = self
            .conn
            .execute(
                "UPDATE boards SET sync_status = 'synced', remote_seq = ?2,
                        dirty = CASE WHEN name = ?3 AND color = ?4 AND position = ?5 THEN 0 ELSE 1 END
                  WHERE id = ?1 AND sync_status IN ('pending_upload','synced')",
                params![board.id, stored.server_seq, board.name, board.color, board.position],
            )
            .local()?;
        if n == 0 && !board_exists(&self.conn, &board.id).local()? {
            // Deleted here while it was being uploaded.
            board.deleted_at = Some(now_ms());
            item(self.remote.upsert_board(&board))?.ok();
        }
        report.updated += 1;
        Ok(true)
    }

    fn push_entry_deletes(&mut self, report: &mut Report) -> RemoteResult<()> {
        let rows: Vec<(String, Option<String>)> = {
            let mut stmt = self
                .conn
                .prepare("SELECT id, remote_path FROM entries WHERE sync_status = 'pending_remote_delete'")
                .local()?;
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
                .local()?
                .collect::<db::Result<_>>()
                .local()?
        };
        for (id, remote_path) in rows {
            let done = self.delete_remote_entry(&id, remote_path.as_deref())?;
            match done {
                Ok(()) => {
                    self.conn
                        .execute(
                            "DELETE FROM entries WHERE id = ?1 AND sync_status = 'pending_remote_delete'",
                            [&id],
                        )
                        .local()?;
                    report.deleted += 1;
                }
                Err(m) => {
                    set_error(&self.conn, &id, &m).local()?;
                    report.failed += 1;
                }
            }
        }
        Ok(())
    }

    /// The file first: if the row went first and the file delete failed, nothing would point
    /// at the file anymore.
    fn delete_remote_entry(&self, id: &str, remote_path: Option<&str>) -> RemoteResult<Result<(), String>> {
        if let Some(name) = remote_path
            && let Err(m) = item(self.remote.delete_object(name))?
        {
            return Ok(Err(m));
        }
        Ok(item(self.remote.delete_entry(id, now_ms()))?.map(drop))
    }

    fn push_uploads(&mut self, report: &mut Report) -> RemoteResult<()> {
        let ids: Vec<String> = {
            let mut stmt = self
                .conn
                .prepare(
                    "SELECT id FROM entries
                      WHERE sync_status = 'pending_upload' AND sync_error IS NULL
                      ORDER BY last_used_at",
                )
                .local()?;
            stmt.query_map([], |r| r.get(0)).local()?.collect::<db::Result<_>>().local()?
        };
        for id in ids {
            match self.upload(&id, report)? {
                Ok(true) => report.uploaded += 1,
                Ok(false) => {}
                Err(m) => {
                    set_error(&self.conn, &id, &m).local()?;
                    report.failed += 1;
                }
            }
        }
        Ok(())
    }

    /// Uploads one entry. `Ok(false)` when it changed meanwhile and there was nothing to do.
    fn upload(&mut self, id: &str, report: &mut Report) -> RemoteResult<Result<bool, String>> {
        let Some(out) = outgoing(&self.conn, id).local()? else {
            return Ok(Ok(false));
        };
        self.ensure_remote_device(&out.device_id)?;

        let mut storage_path = None;
        if let Some(rel) = &out.file_path {
            let Some(path) = media_path(&self.data_dir, rel) else {
                return Ok(Err(format!("invalid media path {rel:?}")));
            };
            if !path.is_file() {
                return Ok(Err("The file of this entry is missing from the media folder.".into()));
            }
            let name = object_name(&out.id, rel);
            let mime = out.mime_type.as_deref().unwrap_or("application/octet-stream");
            if let Err(m) = item(self.remote.put_object(&name, &path, mime))? {
                return Ok(Err(m));
            }
            storage_path = Some(name);
        }

        let mut boards = linked_boards(&self.conn, id).local()?;
        if !self.push_boards_first(&boards, report)? {
            // Sent without the boards that couldn't go; the entry stays dirty for them.
            boards = linked_synced_boards(&self.conn, id).local()?;
        }
        let row = RemoteEntry {
            id: out.id.clone(),
            device_id: out.device_id.clone(),
            kind: out.kind.clone(),
            source: out.source.clone(),
            created_at: out.created_at,
            last_used_at: out.last_used_at,
            content_hash: out.content_hash.clone(),
            preview_text: out.preview_text.clone(),
            text_content: out.text_content.clone(),
            storage_path: storage_path.clone(),
            file_name: out.file_name.clone(),
            mime_type: out.mime_type.clone(),
            byte_size: out.byte_size,
            board_ids: boards.clone(),
            deleted_at: None,
            server_seq: 0,
        };
        let stored = match item(self.remote.upsert_entry(&row))? {
            Ok(s) => s,
            Err(m) => return Ok(Err(m)),
        };
        if stored.deleted_at.is_some() {
            // Deleted in the cloud by another device: deleted here too.
            delete_entry_locally(&mut self.conn, &self.data_dir, id).local()?;
            return Ok(Ok(false));
        }

        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).local()?;
        let status: Option<String> = tx
            .query_row("SELECT sync_status FROM entries WHERE id = ?1", [id], |r| r.get(0))
            .optional()
            .local()?;
        match status.as_deref() {
            None => {
                // Deleted here while uploading: delete the cloud copy too.
                drop(tx);
                self.delete_remote_entry(id, storage_path.as_deref())?.ok();
                return Ok(Ok(false));
            }
            Some("pending_upload") => {
                let dirty = linked_boards(&tx, id).local()? != boards;
                tx.execute(
                    "UPDATE entries SET sync_status = 'synced', remote_seq = ?2,
                            remote_last_used_at = ?3, remote_path = ?4, sync_error = NULL, dirty = ?5
                      WHERE id = ?1",
                    params![id, stored.server_seq, stored.last_used_at, storage_path, dirty],
                )
                .local()?;
            }
            Some(_) => {
                // Being deleted meanwhile: the delete needs to know about the file.
                tx.execute("UPDATE entries SET remote_path = ?2 WHERE id = ?1", params![id, storage_path])
                    .local()?;
            }
        }
        tx.commit().local()?;
        Ok(Ok(true))
    }

    fn push_changes(&mut self, report: &mut Report) -> RemoteResult<()> {
        let rows: Vec<(String, i64, bool)> = {
            let mut stmt = self
                .conn
                .prepare(
                    "SELECT id, last_used_at, text_content IS NOT NULL OR file_path IS NOT NULL
                       FROM entries
                      WHERE sync_status IN ('synced','remote_only','pending_download')
                        AND (dirty = 1 OR last_used_at > coalesce(remote_last_used_at, 0))",
                )
                .local()?;
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
                .local()?
                .collect::<db::Result<_>>()
                .local()?
        };
        for (id, last_used_at, has_content) in rows {
            let mut boards = linked_boards(&self.conn, &id).local()?;
            if !self.push_boards_first(&boards, report)? {
                boards = linked_synced_boards(&self.conn, &id).local()?;
            }
            let patch = EntryPatch { last_used_at, board_ids: boards.clone() };
            let stored = match item(self.remote.patch_entry(&id, &patch))? {
                Ok(s) => s,
                Err(m) => {
                    eprintln!("cloud sync: cannot update entry {id}: {m}");
                    report.failed += 1;
                    continue;
                }
            };
            match stored {
                Some(s) if s.deleted_at.is_some() => {
                    delete_entry_locally(&mut self.conn, &self.data_dir, &id).local()?;
                }
                Some(s) => {
                    let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).local()?;
                    let still = linked_boards(&tx, &id).local()? == boards;
                    tx.execute(
                        "UPDATE entries SET remote_seq = ?2,
                                last_used_at = max(last_used_at, ?3),
                                remote_last_used_at = max(coalesce(remote_last_used_at, 0), ?3),
                                dirty = CASE WHEN ?4 THEN 0 ELSE dirty END
                          WHERE id = ?1",
                        params![id, s.server_seq, s.last_used_at, still],
                    )
                    .local()?;
                    tx.commit().local()?;
                    report.updated += 1;
                }
                None if has_content => {
                    // Gone from the cloud (tables emptied?): upload it again.
                    self.conn
                        .execute(
                            "UPDATE entries SET sync_status = 'pending_upload', remote_seq = NULL,
                                    remote_last_used_at = NULL, remote_path = NULL, dirty = 0
                              WHERE id = ?1",
                            [&id],
                        )
                        .local()?;
                }
                None => {
                    // Only ever existed in the cloud, and it's gone.
                    delete_entry_locally(&mut self.conn, &self.data_dir, &id).local()?;
                }
            }
        }
        Ok(())
    }

    // ---- Pull ----------------------------------------------------------------------------------

    fn pull_devices(&mut self) -> RemoteResult<()> {
        loop {
            let after = cursor(&self.conn, "devices").local()?;
            let page = self.remote.devices_since(after, PAGE)?;
            let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).local()?;
            for d in &page {
                if d.id == self.device_id {
                    check_not_revoked(d)?;
                    tx.execute("UPDATE devices SET remote_seq = ?2 WHERE id = ?1", params![d.id, d.server_seq])
                        .local()?;
                } else {
                    upsert_local_device(&tx, d).local()?;
                }
                self.remote_devices.insert(d.id.clone());
            }
            if let Some(last) = page.last() {
                set_cursor(&tx, "devices", last.server_seq).local()?;
            }
            tx.commit().local()?;
            if page.len() < PAGE {
                return Ok(());
            }
        }
    }

    fn pull_boards(&mut self) -> RemoteResult<()> {
        loop {
            let after = cursor(&self.conn, "boards").local()?;
            let page = self.remote.boards_since(after, PAGE)?;
            let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).local()?;
            for b in &page {
                apply_board(&tx, b).local()?;
            }
            if let Some(last) = page.last() {
                set_cursor(&tx, "boards", last.server_seq).local()?;
            }
            tx.commit().local()?;
            if page.len() < PAGE {
                return Ok(());
            }
        }
    }

    fn pull_entries(&mut self, report: &mut Report) -> RemoteResult<()> {
        loop {
            let after = cursor(&self.conn, "entries").local()?;
            let page = self.remote.entries_since(after, PAGE)?;

            // Entries can only point at devices this database knows. Fetched before the
            // transaction, which must not wait on the network.
            let mut missing: Vec<RemoteDevice> = Vec::new();
            for e in &page {
                if e.deleted_at.is_none()
                    && !device_exists(&self.conn, &e.device_id).local()?
                    && !missing.iter().any(|d| d.id == e.device_id)
                {
                    missing.push(self.remote.get_device(&e.device_id)?.unwrap_or_else(|| RemoteDevice {
                        id: e.device_id.clone(),
                        name: "Unknown device".into(),
                        platform: "linux".into(),
                        revoked_at: None,
                        server_seq: 0,
                    }));
                }
            }

            let mut files_to_remove = Vec::new();
            let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).local()?;
            for d in &missing {
                upsert_local_device(&tx, d).local()?;
            }
            for e in &page {
                if apply_entry(&tx, &self.data_dir, e, &mut files_to_remove).local()? {
                    report.received += 1;
                }
            }
            if let Some(last) = page.last() {
                set_cursor(&tx, "entries", last.server_seq).local()?;
            }
            tx.commit().local()?;
            for rel in files_to_remove {
                remove_file(&self.data_dir, &rel);
            }
            if page.len() < PAGE {
                return Ok(());
            }
        }
    }

    // ---- Downloads -------------------------------------------------------------------------

    fn download(&mut self, report: &mut Report) -> RemoteResult<()> {
        let rows: Vec<(String, Option<String>, String)> = {
            let mut stmt = self
                .conn
                .prepare(
                    "SELECT id, remote_path, content_hash FROM entries
                      WHERE sync_status = 'pending_download' AND sync_error IS NULL
                      ORDER BY last_used_at DESC LIMIT ?1",
                )
                .local()?;
            stmt.query_map([DOWNLOADS_PER_PASS], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
                .local()?
                .collect::<db::Result<_>>()
                .local()?
        };
        if rows.is_empty() {
            return Ok(());
        }
        let media = self.data_dir.join(MEDIA_DIR);
        fs::create_dir_all(&media).map_err(|e| local_io(&media, e))?;

        for (id, remote_path, hash) in rows {
            let Some(name) = remote_path else {
                self.download_failed(&id, "No file in the cloud for this entry.")?;
                report.failed += 1;
                continue;
            };
            let rel = local_media_name(&id, &name);
            let tmp = media.join(format!("{DL_PREFIX}{}", uuid::Uuid::now_v7()));
            let result = fetch_to(&self.remote, &name, &tmp, &hash);
            let got = match result {
                Ok(Ok(())) => fs::rename(&tmp, self.data_dir.join(&rel)).map_err(|e| local_io(&tmp, e)),
                Ok(Err(m)) => {
                    let _ = fs::remove_file(&tmp);
                    self.download_failed(&id, &m)?;
                    report.failed += 1;
                    continue;
                }
                Err(e) => Err(e),
            };
            if let Err(e) = got {
                let _ = fs::remove_file(&tmp);
                return Err(e);
            }
            let n = self
                .conn
                .execute(
                    "UPDATE entries SET file_path = ?2, sync_status = 'synced', sync_error = NULL
                      WHERE id = ?1 AND sync_status = 'pending_download'",
                    params![id, rel],
                )
                .local()?;
            if n == 0 {
                // Deleted (or changed) while downloading.
                remove_file(&self.data_dir, &rel);
            } else {
                report.downloaded += 1;
            }
        }
        Ok(())
    }

    /// Stops retrying: the entry stays in the cloud only, with the reason, until the user asks.
    fn download_failed(&self, id: &str, message: &str) -> RemoteResult<()> {
        self.conn
            .execute(
                "UPDATE entries SET sync_status = 'remote_only', sync_error = ?2
                  WHERE id = ?1 AND sync_status = 'pending_download'",
                params![id, message],
            )
            .local()?;
        Ok(())
    }
}

fn check_not_revoked(d: &RemoteDevice) -> RemoteResult<()> {
    if d.revoked_at.is_some() {
        return Err(RemoteError::Auth(
            "This computer was removed from your Cliplet cloud (its cliplet_devices row has \
             revoked_at set). To let it sync again, see \"Removing a computer\" in \
             docs/supabase.md."
                .into(),
        ));
    }
    Ok(())
}

fn local_io(path: &Path, e: io::Error) -> RemoteError {
    RemoteError::Network(format!("cannot write {}: {e}", path.display()))
}

/// Downloads an object to `tmp`, checking it against the entry's content hash.
/// `Ok(Err(..))` for a problem with this one file.
fn fetch_to<R: Remote>(remote: &R, name: &str, tmp: &Path, hash: &str) -> RemoteResult<Result<(), String>> {
    let file = File::create(tmp).map_err(|e| local_io(tmp, e))?;
    let mut out = HashingWriter { file, hasher: ContentHasher::new() };
    if let Err(m) = item(remote.get_object(name, &mut out))? {
        return Ok(Err(format!("Download failed: {m}")));
    }
    out.file.sync_all().map_err(|e| local_io(tmp, e))?;
    if out.hasher.finish() != hash {
        return Ok(Err("The downloaded file doesn't match the entry (damaged or replaced in the cloud).".into()));
    }
    Ok(Ok(()))
}

struct HashingWriter {
    file: File,
    hasher: ContentHasher,
}

impl Write for HashingWriter {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let n = self.file.write(buf)?;
        self.hasher.update(&buf[..n]);
        Ok(n)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.file.flush()
    }
}

// ---- Local database helpers ------------------------------------------------------------------

fn get_state(conn: &Connection, key: &str) -> db::Result<Option<String>> {
    conn.query_row("SELECT value FROM sync_state WHERE key = ?1", [key], |r| r.get(0)).optional()
}

fn set_state(conn: &Connection, key: &str, value: &str) -> db::Result<()> {
    conn.execute(
        "INSERT INTO sync_state (key, value) VALUES (?1, ?2)
         ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        params![key, value],
    )?;
    Ok(())
}

fn cursor(conn: &Connection, table: &str) -> db::Result<i64> {
    Ok(get_state(conn, &format!("cursor:{table}"))?.and_then(|v| v.parse().ok()).unwrap_or(0))
}

fn set_cursor(conn: &Connection, table: &str, seq: i64) -> db::Result<()> {
    set_state(conn, &format!("cursor:{table}"), &seq.to_string())
}

/// When the last pass finished, epoch ms.
pub fn last_sync_at(conn: &Connection) -> db::Result<Option<i64>> {
    Ok(get_state(conn, "last_pull_at")?.and_then(|v| v.parse().ok()))
}

fn set_error(conn: &Connection, id: &str, message: &str) -> db::Result<()> {
    conn.execute("UPDATE entries SET sync_error = ?2 WHERE id = ?1", params![id, message])?;
    Ok(())
}

fn local_device(conn: &Connection, id: &str) -> db::Result<RemoteDevice> {
    conn.query_row("SELECT id, name, platform FROM devices WHERE id = ?1", [id], |r| {
        Ok(RemoteDevice { id: r.get(0)?, name: r.get(1)?, platform: r.get(2)?, revoked_at: None, server_seq: 0 })
    })
}

fn device_exists(conn: &Connection, id: &str) -> db::Result<bool> {
    Ok(conn.query_row("SELECT 1 FROM devices WHERE id = ?1", [id], |_| Ok(())).optional()?.is_some())
}

fn upsert_local_device(conn: &Connection, d: &RemoteDevice) -> db::Result<()> {
    conn.execute(
        "INSERT INTO devices (id, name, platform, revoked_at, remote_seq) VALUES (?1, ?2, ?3, ?4, ?5)
         ON CONFLICT(id) DO UPDATE SET name = excluded.name, platform = excluded.platform,
                                       revoked_at = excluded.revoked_at, remote_seq = excluded.remote_seq",
        params![d.id, d.name, d.platform, d.revoked_at, d.server_seq],
    )?;
    Ok(())
}

fn board_exists(conn: &Connection, id: &str) -> db::Result<bool> {
    Ok(conn.query_row("SELECT 1 FROM boards WHERE id = ?1", [id], |_| Ok(())).optional()?.is_some())
}

/// Boards of an entry that exist (or are going) in the cloud, sorted.
fn linked_boards(conn: &Connection, entry_id: &str) -> db::Result<Vec<String>> {
    let mut stmt = conn.prepare_cached(
        "SELECT eb.board_id FROM entry_boards eb JOIN boards b ON b.id = eb.board_id
          WHERE eb.entry_id = ?1 AND b.sync_status NOT IN ('local_only','pending_remote_delete')
          ORDER BY eb.board_id",
    )?;
    stmt.query_map([entry_id], |r| r.get(0))?.collect()
}

/// Linked boards that are already in the cloud.
fn linked_synced_boards(conn: &Connection, entry_id: &str) -> db::Result<Vec<String>> {
    let mut stmt = conn.prepare_cached(
        "SELECT eb.board_id FROM entry_boards eb JOIN boards b ON b.id = eb.board_id
          WHERE eb.entry_id = ?1 AND b.sync_status = 'synced'
          ORDER BY eb.board_id",
    )?;
    stmt.query_map([entry_id], |r| r.get(0))?.collect()
}

/// Boards with something to push (new, changed, deleted); only those in `ids` when given.
fn boards_to_push(conn: &Connection, ids: Option<&[String]>) -> db::Result<Vec<(RemoteBoard, String)>> {
    let mut stmt = conn.prepare_cached(
        "SELECT id, name, color, position, created_at, updated_at, sync_status
           FROM boards
          WHERE sync_status IN ('pending_upload','pending_remote_delete') OR dirty = 1",
    )?;
    let rows = stmt.query_map([], |r| {
        Ok((
            RemoteBoard {
                id: r.get(0)?,
                name: r.get(1)?,
                color: r.get(2)?,
                position: r.get(3)?,
                created_at: r.get(4)?,
                updated_at: r.get(5)?,
                deleted_at: None,
                server_seq: 0,
            },
            r.get::<_, String>(6)?,
        ))
    })?;
    let mut out = Vec::new();
    for row in rows {
        let row = row?;
        if ids.is_none_or(|ids| ids.contains(&row.0.id)) {
            out.push(row);
        }
    }
    Ok(out)
}

/// Sets an entry's boards to `board_ids` (those this database knows), without flagging it for
/// upload: the cloud already has this list.
fn replace_links(conn: &Connection, entry_id: &str, board_ids: &[String], added_at: i64) -> db::Result<()> {
    conn.execute("DELETE FROM entry_boards WHERE entry_id = ?1", [entry_id])?;
    for b in board_ids {
        conn.execute(
            "INSERT OR IGNORE INTO entry_boards (entry_id, board_id, added_at)
             SELECT ?1, id, ?3 FROM boards WHERE id = ?2 AND sync_status <> 'pending_remote_delete'",
            params![entry_id, b, added_at],
        )?;
    }
    // The link triggers set dirty; this list came from the cloud.
    conn.execute("UPDATE entries SET dirty = 0 WHERE id = ?1", [entry_id])?;
    Ok(())
}

fn known(conn: &Connection, board_ids: &[String]) -> db::Result<Vec<String>> {
    let mut out = Vec::new();
    for b in board_ids {
        let ok = conn
            .query_row(
                "SELECT 1 FROM boards WHERE id = ?1 AND sync_status <> 'pending_remote_delete'",
                [b],
                |_| Ok(()),
            )
            .optional()?
            .is_some();
        if ok {
            out.push(b.clone());
        }
    }
    out.sort();
    out.dedup();
    Ok(out)
}

/// Deletes a board that was deleted in the cloud. The entries that were in it keep their
/// `dirty` flag as it was: the cloud already has their new board lists.
fn delete_board_locally(conn: &mut Connection, id: &str) -> db::Result<()> {
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    delete_board_in(&tx, id)?;
    tx.commit()
}

fn delete_board_in(conn: &Connection, id: &str) -> db::Result<()> {
    let clean: Vec<String> = {
        let mut stmt = conn.prepare(
            "SELECT e.id FROM entry_boards eb JOIN entries e ON e.id = eb.entry_id
              WHERE eb.board_id = ?1 AND e.dirty = 0",
        )?;
        stmt.query_map([id], |r| r.get(0))?.collect::<db::Result<_>>()?
    };
    conn.execute("DELETE FROM boards WHERE id = ?1", [id])?;
    for e in clean {
        conn.execute("UPDATE entries SET dirty = 0 WHERE id = ?1", [e])?;
    }
    Ok(())
}

fn apply_board(conn: &Connection, b: &RemoteBoard) -> db::Result<()> {
    let local: Option<(String, bool, Option<i64>)> = conn
        .query_row("SELECT sync_status, dirty, remote_seq FROM boards WHERE id = ?1", [&b.id], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?))
        })
        .optional()?;
    if let Some((_, _, Some(seq))) = &local
        && *seq >= b.server_seq
    {
        return Ok(()); // Our own write coming back, or older.
    }
    if b.deleted_at.is_some() {
        if local.is_some() {
            delete_board_in(conn, &b.id)?;
        }
        return Ok(());
    }
    match local {
        None => {
            conn.execute(
                "INSERT INTO boards (id, name, color, position, created_at, updated_at, sync_status,
                                     dirty, remote_seq)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, 'synced', 0, ?7)",
                params![b.id, b.name, b.color, b.position, b.created_at, b.updated_at, b.server_seq],
            )?;
        }
        // Changed here too, or being deleted here: ours goes up next and wins.
        Some((status, dirty, _)) if dirty || status == "pending_remote_delete" => {}
        Some(_) => {
            conn.execute(
                "UPDATE boards SET name = ?2, color = ?3, position = ?4, updated_at = ?5,
                        sync_status = 'synced', remote_seq = ?6
                  WHERE id = ?1",
                params![b.id, b.name, b.color, b.position, b.updated_at, b.server_seq],
            )?;
            // The edit trigger flags it; these values came from the cloud.
            conn.execute("UPDATE boards SET dirty = 0 WHERE id = ?1", [&b.id])?;
        }
    }
    Ok(())
}

/// Applies one received entry. Returns true when it was new here. Files to delete once the
/// transaction commits are added to `files_to_remove`.
fn apply_entry(
    conn: &Connection,
    data_dir: &Path,
    e: &RemoteEntry,
    files_to_remove: &mut Vec<String>,
) -> db::Result<bool> {
    struct Here {
        status: String,
        dirty: bool,
        remote_seq: Option<i64>,
        file_path: Option<String>,
    }
    let here: Option<Here> = conn
        .query_row(
            "SELECT sync_status, dirty, remote_seq, file_path FROM entries WHERE id = ?1",
            [&e.id],
            |r| Ok(Here { status: r.get(0)?, dirty: r.get(1)?, remote_seq: r.get(2)?, file_path: r.get(3)? }),
        )
        .optional()?;

    if let Some(Here { remote_seq: Some(seq), .. }) = &here
        && *seq >= e.server_seq
    {
        return Ok(false); // Our own write coming back, or older.
    }

    if e.deleted_at.is_some() {
        if let Some(h) = here {
            conn.execute("DELETE FROM entries WHERE id = ?1", [&e.id])?;
            files_to_remove.extend(h.file_path);
        }
        return Ok(false);
    }

    if let Some(h) = here {
        if h.status == "pending_remote_delete" {
            return Ok(false);
        }
        let status = if h.status == "pending_upload" { "synced" } else { h.status.as_str() };
        conn.execute(
            "UPDATE entries SET last_used_at = max(last_used_at, ?2),
                    remote_last_used_at = max(coalesce(remote_last_used_at, 0), ?2),
                    remote_seq = ?3, sync_status = ?4,
                    remote_path = coalesce(remote_path, ?5)
              WHERE id = ?1",
            params![e.id, e.last_used_at, e.server_seq, status, e.storage_path],
        )?;
        if !h.dirty {
            replace_links(conn, &e.id, &e.board_ids, e.last_used_at)?;
        }
        return Ok(false);
    }

    // New here. The same content captured on this computer and not yet in the cloud is merged
    // into it, so it doesn't show twice: its boards and last use carry over, its file is reused.
    let dup: Option<(String, i64, Option<String>)> = conn
        .query_row(
            "SELECT id, last_used_at, file_path FROM entries
              WHERE content_hash = ?1 AND sync_status IN ('local_only','pending_upload')
              ORDER BY last_used_at DESC LIMIT 1",
            [&e.content_hash],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()?;

    let (status, file_path) = match (&e.text_content, &e.storage_path) {
        (Some(_), _) => ("synced", None),
        (None, Some(name)) => {
            let reuse = dup.as_ref().and_then(|(_, _, f)| f.as_ref()).and_then(|rel| {
                let from = media_path(data_dir, rel)?;
                let to_rel = local_media_name(&e.id, name);
                fs::rename(&from, data_dir.join(&to_rel)).ok().map(|()| to_rel)
            });
            match reuse {
                Some(rel) => ("synced", Some(rel)),
                None if e.byte_size <= AUTO_DOWNLOAD_MAX => ("pending_download", None),
                None => ("remote_only", None),
            }
        }
        // A row with no content can't be used: skip it.
        (None, None) => return Ok(false),
    };

    conn.execute(
        "INSERT INTO entries (id, device_id, kind, source, created_at, last_used_at,
                              remote_last_used_at, content_hash, preview_text, text_content,
                              file_path, remote_path, file_name, mime_type, byte_size,
                              sync_status, remote_seq)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16)",
        params![
            e.id,
            e.device_id,
            e.kind,
            e.source,
            e.created_at,
            e.last_used_at,
            e.content_hash,
            e.preview_text,
            e.text_content,
            file_path,
            e.storage_path,
            e.file_name,
            e.mime_type,
            e.byte_size,
            status,
            e.server_seq,
        ],
    )?;
    replace_links(conn, &e.id, &e.board_ids, e.last_used_at)?;

    if let Some((dup_id, dup_used, dup_file)) = dup {
        conn.execute(
            "INSERT OR IGNORE INTO entry_boards (entry_id, board_id, added_at)
             SELECT ?1, board_id, added_at FROM entry_boards WHERE entry_id = ?2",
            params![e.id, dup_id],
        )?;
        conn.execute(
            "UPDATE entries SET last_used_at = max(last_used_at, ?2), dirty = 0 WHERE id = ?1",
            params![e.id, dup_used],
        )?;
        conn.execute("DELETE FROM entries WHERE id = ?1", [&dup_id])?;
        // Boards the duplicate added go up with the entry.
        if linked_boards(conn, &e.id)? != known(conn, &e.board_ids)? {
            conn.execute("UPDATE entries SET dirty = 1 WHERE id = ?1", [&e.id])?;
        }
        if file_path.is_none() {
            files_to_remove.extend(dup_file);
        }
    }
    Ok(true)
}

/// What an upload sends, read from the local row.
struct Outgoing {
    id: String,
    device_id: String,
    kind: String,
    source: String,
    created_at: i64,
    last_used_at: i64,
    content_hash: String,
    preview_text: Option<String>,
    text_content: Option<String>,
    file_path: Option<String>,
    file_name: Option<String>,
    mime_type: Option<String>,
    byte_size: i64,
}

fn outgoing(conn: &Connection, id: &str) -> db::Result<Option<Outgoing>> {
    conn.query_row(
        "SELECT id, device_id, kind, source, created_at, last_used_at, content_hash, preview_text,
                text_content, file_path, file_name, mime_type, byte_size
           FROM entries WHERE id = ?1 AND sync_status = 'pending_upload'",
        [id],
        |r| {
            Ok(Outgoing {
                id: r.get(0)?,
                device_id: r.get(1)?,
                kind: r.get(2)?,
                source: r.get(3)?,
                created_at: r.get(4)?,
                last_used_at: r.get(5)?,
                content_hash: r.get(6)?,
                preview_text: r.get(7)?,
                text_content: r.get(8)?,
                file_path: r.get(9)?,
                file_name: r.get(10)?,
                mime_type: r.get(11)?,
                byte_size: r.get(12)?,
            })
        },
    )
    .optional()
}

/// Deletes an entry and its file because the cloud says it was deleted.
fn delete_entry_locally(conn: &mut Connection, data_dir: &Path, id: &str) -> db::Result<()> {
    let file: Option<Option<String>> = conn
        .query_row("DELETE FROM entries WHERE id = ?1 RETURNING file_path", [id], |r| r.get(0))
        .optional()?;
    if let Some(Some(rel)) = file {
        remove_file(data_dir, &rel);
    }
    Ok(())
}

/// The extension of a file name, if it is short and plain (letters and digits only).
fn plain_ext(name: &str) -> Option<&str> {
    let (_, ext) = name.rsplit_once('.')?;
    (!ext.is_empty() && ext.len() <= 10 && ext.chars().all(|c| c.is_ascii_alphanumeric())).then_some(ext)
}

/// Name of an entry's file in the bucket: `<entry id>.<ext>`. Built from the id rather than taken
/// from the local path so it is always a safe object name.
fn object_name(id: &str, rel: &str) -> String {
    match plain_ext(rel) {
        Some(ext) => format!("{id}.{ext}"),
        None => id.to_string(),
    }
}

/// Where a downloaded file goes: `media/<entry id>.<ext>`, never a name chosen by the cloud.
fn local_media_name(id: &str, object: &str) -> String {
    let safe_id: String = id.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-').collect();
    match plain_ext(object) {
        Some(ext) => format!("{MEDIA_DIR}/{safe_id}.{ext}"),
        None => format!("{MEDIA_DIR}/{safe_id}"),
    }
}

fn remove_file(data_dir: &Path, rel: &str) {
    if let Some(path) = media_path(data_dir, rel) {
        match fs::remove_file(&path) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => eprintln!("cloud sync: cannot delete {}: {e}", path.display()),
        }
    }
}

/// Partial downloads left by a pass that was interrupted.
fn remove_partial_downloads(data_dir: &Path) {
    let Ok(dir) = fs::read_dir(data_dir.join(MEDIA_DIR)) else { return };
    for entry in dir.flatten() {
        if entry.file_name().to_string_lossy().starts_with(DL_PREFIX) {
            let _ = fs::remove_file(entry.path());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn file_names_are_built_from_the_id() {
        let id = "0190f0aa-0000-7000-8000-000000000001";
        assert_eq!(object_name(id, "media/x.png"), format!("{id}.png"));
        assert_eq!(object_name(id, "media/x"), id);
        assert_eq!(object_name(id, "media/x.p n g"), id);
        assert_eq!(local_media_name(id, &format!("{id}.png")), format!("media/{id}.png"));
        assert_eq!(local_media_name("../../etc", "a.sh"), "media/etc.sh");
        assert_eq!(local_media_name(id, "../evil/x"), format!("media/{id}"));
    }
}
