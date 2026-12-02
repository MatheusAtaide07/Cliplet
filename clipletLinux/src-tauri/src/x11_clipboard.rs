//! Copy-back in an X11 session, through GTK's clipboard. Tauri's window already runs on GTK,
//! which serves the selection to other apps (INCR transfers included) while Cliplet runs, and
//! hands it to a clipboard manager when Cliplet quits, if there is one: X11 otherwise drops a
//! selection when its owner exits.

use std::{sync::mpsc, time::Duration};

use gtk::{gdk, glib::translate::ToGlibPtr};
use tauri::AppHandle;

use crate::clipboard::ClipData;

/// GTK may only be used from the main thread. Sync commands normally run there; otherwise the
/// call is sent to it and the result awaited.
pub fn set(app: &AppHandle, data: ClipData) -> Result<(), String> {
    if gtk::is_initialized_main_thread() {
        return set_now(data);
    }
    let (tx, rx) = mpsc::channel();
    app.run_on_main_thread(move || {
        let _ = tx.send(set_now(data));
    })
    .map_err(|e| format!("cannot set the clipboard: {e}"))?;
    rx.recv_timeout(Duration::from_secs(5))
        .map_err(|_| "cannot set the clipboard: the window didn't respond".to_string())?
}

fn set_now(data: ClipData) -> Result<(), String> {
    let clipboard = gtk::Clipboard::get(&gdk::SELECTION_CLIPBOARD);
    match data {
        // GTK offers it as UTF8_STRING, STRING, TEXT, text/plain…, the same UTF-8 the daemon
        // stored. Stored text is always valid UTF-8 (the daemon decoded it to a String).
        ClipData::Text(bytes) => clipboard.set_text(&String::from_utf8_lossy(&bytes)),
        ClipData::File(url) => offer(
            &clipboard,
            vec![
                ("text/uri-list".into(), ClipData::uri_list(&url)),
                // What GTK file managers (Nautilus, Caja, Nemo, Thunar) paste files from.
                ("x-special/gnome-copied-files".into(), format!("copy\n{url}").into_bytes()),
            ],
        )?,
        ClipData::Bytes { mime, bytes } => offer(&clipboard, vec![(mime, bytes)])?,
    }
    // SAFETY: `clipboard` is a live GtkClipboard, we are on the GTK main thread (both callers
    // ensure it), and a null target list with length 0 means "all targets may be stored".
    unsafe { gtk::ffi::gtk_clipboard_set_can_store(clipboard.to_glib_none().0, std::ptr::null(), 0) };
    Ok(())
}

/// Takes the clipboard, offering each `(mime, bytes)` pair; GTK calls back when an app pastes.
fn offer(clipboard: &gtk::Clipboard, items: Vec<(String, Vec<u8>)>) -> Result<(), String> {
    let targets: Vec<gtk::TargetEntry> = items
        .iter()
        .enumerate()
        .map(|(i, (mime, _))| gtk::TargetEntry::new(mime, gtk::TargetFlags::empty(), i as u32))
        .collect();
    let taken = clipboard.set_with_data(&targets, move |_, selection, info| {
        if let Some((_, bytes)) = items.get(info as usize) {
            selection.set(&selection.target(), 8, bytes);
        }
    });
    if taken { Ok(()) } else { Err("cannot take the X11 clipboard".into()) }
}
