//! Clipboard capture daemon for Wayland compositors with the data-control protocol
//! (KDE Plasma, wlroots: Sway, Hyprland…). Every copy is classified and saved to the local
//! SQLite database; binary content and large text go to the `media/` folder. A background
//! thread deletes entries that weren't used for `settings.retention_days` days.

mod capture;
mod store;

use std::{path::PathBuf, process::ExitCode, thread, time::Duration};

use cliplet_core::{db, now_ms, paths, retention};
use wl_clipboard_rs::{
    paste::{Error, Seat},
    watch::{ClipboardEvent, ClipboardType, Watcher},
};

use store::{Outcome, Store};

fn main() -> ExitCode {
    let data_dir = paths::data_dir();
    let mut store = match Store::open(data_dir.clone()) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("cannot open the database in {}: {e}", data_dir.display());
            return ExitCode::FAILURE;
        }
    };
    println!("cliplet daemon: saving to {}", data_dir.display());
    spawn_purge_timer(data_dir);

    let mut watcher = match Watcher::new(ClipboardType::Regular, Seat::Unspecified) {
        Ok(w) => w,
        Err(e @ Error::MissingProtocol { .. }) => {
            eprintln!("{e}");
            return ExitCode::FAILURE;
        }
        Err(e) => {
            eprintln!("cannot watch the clipboard: {e}");
            return ExitCode::FAILURE;
        }
    };

    // The first event is the selection that was already there when the daemon started. If it is
    // already in the history, leave its last_used_at alone so a restart doesn't reorder history.
    let mut first = true;
    loop {
        let event = match watcher.next_event() {
            Ok(Some(event)) => event,
            Ok(None) => return ExitCode::SUCCESS,
            Err(e) => {
                eprintln!("clipboard error: {e}");
                return ExitCode::FAILURE;
            }
        };
        if let ClipboardEvent::Changed { mime_types, mut offer, .. } = event {
            match capture::read(&mime_types, &mut offer, &store) {
                Ok(items) => {
                    for item in items {
                        match store.ingest(item, !first) {
                            Ok(outcome) => log(&outcome),
                            Err(e) => eprintln!("failed to save clipboard entry: {e}"),
                        }
                    }
                }
                Err(e) => eprintln!("failed to read clipboard: {e}"),
            }
        }
        first = false;
    }
}

/// How often expired entries are looked for. The setting is re-read on every pass, so a change
/// made in the app applies without restarting the daemon.
const PURGE_EVERY: Duration = Duration::from_secs(60 * 60);

/// Runs [`retention::purge_expired`] now and then every [`PURGE_EVERY`], on its own thread and
/// connection (the main thread is blocked waiting for clipboard events).
fn spawn_purge_timer(data_dir: PathBuf) {
    let spawned = thread::Builder::new().name("purge".into()).spawn(move || {
        let mut conn = match db::open(&data_dir.join(paths::DB_FILE)) {
            Ok(c) => c,
            Err(e) => {
                eprintln!("purge timer disabled, cannot open the database: {e}");
                return;
            }
        };
        loop {
            match retention::purge_expired(&mut conn, &data_dir, now_ms()) {
                Ok(0) => {}
                Ok(n) => println!(
                    "purged {n} entries unused for {} days",
                    retention::retention_days(&conn)
                ),
                Err(e) => eprintln!("failed to purge expired entries: {e}"),
            }
            thread::sleep(PURGE_EVERY);
        }
    });
    if let Err(e) = spawned {
        eprintln!("cannot start the purge timer: {e}");
    }
}

fn log(outcome: &Outcome) {
    match outcome {
        Outcome::New { kind, file_path: Some(path), size, .. } => {
            println!("new {} {path} {}", kind.as_str(), human_size(*size));
        }
        Outcome::New { id, kind, file_path: None, size } => {
            println!("new {} {id} {}", kind.as_str(), human_size(*size));
        }
        Outcome::Duplicate { id, kind, touched: true } => println!("dup {kind} → touched {id}"),
        Outcome::Duplicate { id, kind, touched: false } => println!("dup {kind} {id} (already saved)"),
    }
}

fn human_size(bytes: u64) -> String {
    const UNITS: [&str; 4] = ["B", "KB", "MB", "GB"];
    let mut size = bytes as f64;
    let mut unit = 0;
    while size >= 1024.0 && unit < UNITS.len() - 1 {
        size /= 1024.0;
        unit += 1;
    }
    if unit == 0 { format!("{bytes} B") } else { format!("{size:.1} {}", UNITS[unit]) }
}
