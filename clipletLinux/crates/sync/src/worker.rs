//! The background thread that runs sync passes: every [`POLL`] while things work, sooner when
//! [`Worker::nudge`]d (the user sent something to the cloud), and with growing pauses after
//! network errors. It has its own SQLite connection.
//!
//! The API key is read through the `load_key` callback (the app's keyring code) only when the
//! worker starts, on [`Worker::reconfigure`] and on [`Worker::sync_now`] after a failure, never on
//! every pass: a locked keyring would prompt the user again and again.

use std::{
    path::PathBuf,
    sync::{
        Arc, Mutex,
        mpsc::{self, Receiver, RecvTimeoutError, Sender},
    },
    thread,
    time::Duration,
};

use cliplet_core::db;
use serde::Serialize;

use crate::{
    config::{self, CloudConfig},
    engine::{Engine, Report},
    remote::RemoteError,
    supabase::Supabase,
};

/// Pause between passes while everything works.
pub const POLL: Duration = Duration::from_secs(30);
/// Longest pause after repeated network errors.
const MAX_BACKOFF: Duration = Duration::from_secs(5 * 60);
/// Pause after a key or setup problem, which needs the user anyway.
const CONFIG_RETRY: Duration = Duration::from_secs(5 * 60);

pub type KeyLoader = Box<dyn Fn() -> Result<Option<String>, String> + Send>;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum State {
    /// No project URL or no API key.
    NotConfigured,
    Syncing,
    /// Last pass worked.
    Idle,
    /// Can't reach Supabase; retrying by itself.
    Offline,
    /// Needs the user: key refused, project not set up, keyring locked, device removed.
    Error,
}

#[derive(Debug, Clone, Serialize)]
pub struct Status {
    pub state: State,
    pub message: Option<String>,
    /// What the last successful pass did.
    pub last_report: Option<Report>,
}

enum Msg {
    /// Something to push: run a pass soon.
    Nudge,
    /// The user asked: re-read the configuration if it failed, retry failed items.
    SyncNow,
    /// The URL or key changed.
    Reconfigure,
}

#[derive(Clone)]
pub struct Worker {
    tx: Sender<Msg>,
    status: Arc<Mutex<Status>>,
}

impl Worker {
    /// Starts the thread. `db_path` is the shared SQLite file, `data_dir` holds `media/`.
    pub fn spawn(db_path: PathBuf, data_dir: PathBuf, load_key: KeyLoader) -> std::io::Result<Self> {
        let (tx, rx) = mpsc::channel();
        let status = Arc::new(Mutex::new(Status {
            state: State::NotConfigured,
            message: None,
            last_report: None,
        }));
        let shared = status.clone();
        thread::Builder::new()
            .name("cloud-sync".into())
            .spawn(move || run(rx, &shared, &db_path, &data_dir, &*load_key))?;
        Ok(Worker { tx, status })
    }

    pub fn status(&self) -> Status {
        self.status.lock().map(|s| s.clone()).unwrap_or_else(|e| e.into_inner().clone())
    }

    pub fn nudge(&self) {
        let _ = self.tx.send(Msg::Nudge);
    }

    pub fn sync_now(&self) {
        let _ = self.tx.send(Msg::SyncNow);
    }

    pub fn reconfigure(&self) {
        let _ = self.tx.send(Msg::Reconfigure);
    }
}

fn set(status: &Mutex<Status>, state: State, message: Option<String>, report: Option<Report>) {
    let mut s = status.lock().unwrap_or_else(|e| e.into_inner());
    s.state = state;
    s.message = message;
    if report.is_some() {
        s.last_report = report;
    }
}

/// The engine for the saved configuration, or why there is none.
fn configure(
    db_path: &std::path::Path,
    data_dir: &std::path::Path,
    load_key: &dyn Fn() -> Result<Option<String>, String>,
) -> Result<Engine<Supabase>, (State, String)> {
    let conn = db::open(db_path).map_err(|e| (State::Error, format!("cannot open the database: {e}")))?;
    let url = config::project_url(&conn).map_err(|e| (State::Error, e.to_string()))?;
    let key = load_key().map_err(|e| (State::Error, e))?;
    let (url, key) = match (url, key) {
        (Some(u), Some(k)) => (u, k),
        (None, Some(_)) => return Err((State::NotConfigured, "Add your Supabase project URL.".into())),
        (Some(_), None) => return Err((State::NotConfigured, "Add your Supabase API key.".into())),
        (None, None) => {
            return Err((State::NotConfigured, "Add your Supabase project URL and API key.".into()));
        }
    };
    let cfg = CloudConfig { url: url.clone(), key };
    Engine::new(conn, data_dir.to_path_buf(), Supabase::new(&cfg), &url)
        .map_err(|e| (State::Error, e.to_string()))
}

fn run(
    rx: Receiver<Msg>,
    status: &Mutex<Status>,
    db_path: &std::path::Path,
    data_dir: &std::path::Path,
    load_key: &dyn Fn() -> Result<Option<String>, String>,
) {
    let mut engine: Option<Engine<Supabase>> = None;
    let mut load_config = true;
    let mut retry_failed = false;
    let mut backoff = POLL;

    loop {
        if load_config {
            load_config = false;
            engine = match configure(db_path, data_dir, load_key) {
                Ok(e) => Some(e),
                Err((state, message)) => {
                    set(status, state, Some(message), None);
                    None
                }
            };
        }

        // How long to wait for a message before the next pass; None = until one comes.
        let wait = match engine.as_mut() {
            None => None,
            Some(engine) => {
                set(status, State::Syncing, None, None);
                let result = engine.sync(retry_failed);
                retry_failed = false;
                match result {
                    Ok(report) => {
                        backoff = POLL;
                        let message = (report.failed > 0)
                            .then(|| format!("{} item(s) could not be synced.", report.failed));
                        set(status, State::Idle, message, Some(report));
                        Some(POLL)
                    }
                    Err(RemoteError::Network(m)) => {
                        set(status, State::Offline, Some(m), None);
                        let wait = backoff;
                        backoff = (backoff * 2).min(MAX_BACKOFF);
                        Some(wait)
                    }
                    Err(e) => {
                        set(status, State::Error, Some(e.to_string()), None);
                        Some(CONFIG_RETRY)
                    }
                }
            }
        };

        let first = match wait {
            Some(d) => match rx.recv_timeout(d) {
                Ok(m) => Some(m),
                Err(RecvTimeoutError::Timeout) => None,
                Err(RecvTimeoutError::Disconnected) => return,
            },
            None => match rx.recv() {
                Ok(m) => Some(m),
                Err(_) => return,
            },
        };
        // Handle everything that piled up, then run one pass for all of it.
        for msg in first.into_iter().chain(rx.try_iter()) {
            match msg {
                Msg::Nudge => {}
                Msg::SyncNow => {
                    retry_failed = true;
                    backoff = POLL;
                    if engine.is_none() {
                        load_config = true;
                    }
                }
                Msg::Reconfigure => {
                    load_config = true;
                    backoff = POLL;
                }
            }
        }
    }
}
