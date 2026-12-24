//! In-memory [`Remote`] with the rules setup.sql puts in the database: every write gets the next
//! `server_seq`, deletes are final, `last_used_at` only grows, deleted entries keep no content.

use std::{
    cell::RefCell,
    collections::BTreeMap,
    io::Write,
    path::Path,
    rc::Rc,
};

use crate::remote::{EntryPatch, Remote, RemoteBoard, RemoteDevice, RemoteEntry, RemoteError, RemoteResult};

pub type Hook = Box<dyn FnMut()>;

#[derive(Default)]
pub struct State {
    seq: i64,
    pub devices: BTreeMap<String, RemoteDevice>,
    pub boards: BTreeMap<String, RemoteBoard>,
    pub entries: BTreeMap<String, RemoteEntry>,
    pub objects: BTreeMap<String, Vec<u8>>,
    /// Every call fails with this (the network is down, the key is wrong...).
    pub fail_all: Option<RemoteError>,
    /// Object uploads are refused (file too large).
    pub reject_puts: bool,
    /// The project isn't set up.
    pub not_set_up: bool,
    /// Runs in the middle of the next entry upsert, as if the user did something meanwhile.
    pub during_upsert_entry: Option<Hook>,
    pub calls: usize,
}

impl State {
    fn next(&mut self) -> i64 {
        self.seq += 1;
        self.seq
    }

    fn gate(&mut self) -> RemoteResult<()> {
        self.calls += 1;
        match &self.fail_all {
            Some(e) => Err(e.clone()),
            None => Ok(()),
        }
    }
}

#[derive(Clone, Default)]
pub struct Fake(pub Rc<RefCell<State>>);

impl Fake {
    pub fn state(&self) -> std::cell::RefMut<'_, State> {
        self.0.borrow_mut()
    }
}

fn scrub(e: &mut RemoteEntry) {
    if e.deleted_at.is_some() {
        e.preview_text = None;
        e.text_content = None;
        e.storage_path = None;
        e.file_name = None;
        e.board_ids.clear();
    }
}

impl Remote for Fake {
    fn check_setup(&self) -> RemoteResult<()> {
        let mut s = self.state();
        s.gate()?;
        if s.not_set_up {
            return Err(RemoteError::Setup("tables missing".into()));
        }
        Ok(())
    }

    fn upsert_device(&self, device: &RemoteDevice) -> RemoteResult<RemoteDevice> {
        let mut s = self.state();
        s.gate()?;
        let seq = s.next();
        let revoked_at = s.devices.get(&device.id).and_then(|d| d.revoked_at);
        let row = RemoteDevice { revoked_at, server_seq: seq, ..device.clone() };
        s.devices.insert(row.id.clone(), row.clone());
        Ok(row)
    }

    fn get_device(&self, id: &str) -> RemoteResult<Option<RemoteDevice>> {
        let mut s = self.state();
        s.gate()?;
        Ok(s.devices.get(id).cloned())
    }

    fn upsert_board(&self, board: &RemoteBoard) -> RemoteResult<RemoteBoard> {
        let mut s = self.state();
        s.gate()?;
        let seq = s.next();
        let mut row = RemoteBoard { server_seq: seq, ..board.clone() };
        if let Some(old) = s.boards.get(&board.id) {
            row.created_at = old.created_at;
            row.deleted_at = old.deleted_at.or(row.deleted_at);
        }
        s.boards.insert(row.id.clone(), row.clone());
        Ok(row)
    }

    fn upsert_entry(&self, entry: &RemoteEntry) -> RemoteResult<RemoteEntry> {
        let hook = {
            let mut s = self.state();
            s.gate()?;
            s.during_upsert_entry.take()
        };
        if let Some(mut hook) = hook {
            hook();
        }
        let mut s = self.state();
        let seq = s.next();
        let mut row = RemoteEntry { server_seq: seq, ..entry.clone() };
        if let Some(old) = s.entries.get(&entry.id) {
            row.created_at = old.created_at;
            row.device_id = old.device_id.clone();
            row.last_used_at = row.last_used_at.max(old.last_used_at);
            row.deleted_at = old.deleted_at.or(row.deleted_at);
        }
        scrub(&mut row);
        s.entries.insert(row.id.clone(), row.clone());
        Ok(row)
    }

    fn patch_entry(&self, id: &str, patch: &EntryPatch) -> RemoteResult<Option<RemoteEntry>> {
        let mut s = self.state();
        s.gate()?;
        let seq = s.next();
        let Some(row) = s.entries.get_mut(id) else { return Ok(None) };
        row.last_used_at = row.last_used_at.max(patch.last_used_at);
        row.board_ids = patch.board_ids.clone();
        row.server_seq = seq;
        scrub(row);
        Ok(Some(row.clone()))
    }

    fn delete_entry(&self, id: &str, deleted_at: i64) -> RemoteResult<Option<RemoteEntry>> {
        let mut s = self.state();
        s.gate()?;
        let seq = s.next();
        let Some(row) = s.entries.get_mut(id) else { return Ok(None) };
        row.deleted_at = row.deleted_at.or(Some(deleted_at));
        row.server_seq = seq;
        scrub(row);
        Ok(Some(row.clone()))
    }

    fn devices_since(&self, after: i64, limit: usize) -> RemoteResult<Vec<RemoteDevice>> {
        let mut s = self.state();
        s.gate()?;
        let mut rows: Vec<_> = s.devices.values().filter(|d| d.server_seq > after).cloned().collect();
        rows.sort_by_key(|d| d.server_seq);
        rows.truncate(limit);
        Ok(rows)
    }

    fn boards_since(&self, after: i64, limit: usize) -> RemoteResult<Vec<RemoteBoard>> {
        let mut s = self.state();
        s.gate()?;
        let mut rows: Vec<_> = s.boards.values().filter(|b| b.server_seq > after).cloned().collect();
        rows.sort_by_key(|b| b.server_seq);
        rows.truncate(limit);
        Ok(rows)
    }

    fn entries_since(&self, after: i64, limit: usize) -> RemoteResult<Vec<RemoteEntry>> {
        let mut s = self.state();
        s.gate()?;
        let mut rows: Vec<_> = s.entries.values().filter(|e| e.server_seq > after).cloned().collect();
        rows.sort_by_key(|e| e.server_seq);
        rows.truncate(limit);
        Ok(rows)
    }

    fn put_object(&self, name: &str, file: &Path, _mime_type: &str) -> RemoteResult<()> {
        let mut s = self.state();
        s.gate()?;
        if s.reject_puts {
            return Err(RemoteError::Rejected("Payload too large (HTTP 413)".into()));
        }
        let bytes = std::fs::read(file).map_err(|e| RemoteError::Rejected(e.to_string()))?;
        s.objects.insert(name.to_string(), bytes);
        Ok(())
    }

    fn get_object(&self, name: &str, out: &mut dyn Write) -> RemoteResult<()> {
        let mut s = self.state();
        s.gate()?;
        let bytes = s
            .objects
            .get(name)
            .ok_or_else(|| RemoteError::Rejected("Object not found (HTTP 404)".into()))?;
        out.write_all(bytes).map_err(|e| RemoteError::Network(e.to_string()))
    }

    fn delete_object(&self, name: &str) -> RemoteResult<()> {
        let mut s = self.state();
        s.gate()?;
        s.objects.remove(name);
        Ok(())
    }
}
