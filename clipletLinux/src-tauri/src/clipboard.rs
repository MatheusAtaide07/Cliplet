//! Puts an entry back on the clipboard, through the backend the session uses: the Wayland
//! data-control protocol (like the daemon) or, in an X11 session, GTK's clipboard
//! ([`crate::x11_clipboard`]). Only the chosen backend is used.

use cliplet_core::session::{self, DisplayServer};
use tauri::AppHandle;
use url::Url;
use wl_clipboard_rs::copy::{MimeSource, MimeType, Options, Source};

use crate::x11_clipboard;

/// What to put on the clipboard. The exact stored bytes are offered, so when the daemon sees
/// the copy its hash matches the existing row and it only touches it.
pub enum ClipData {
    /// UTF-8 text: text, link and color entries, inline or stored in a file.
    Text(Vec<u8>),
    /// A stored file, offered like a file manager copy so it can be pasted as a file.
    File(Url),
    /// Anything else, in its own MIME type (images, unknown types).
    Bytes { mime: String, bytes: Vec<u8> },
}

impl ClipData {
    /// The `text/uri-list` form of a file (RFC 2483 wants CRLF line ends).
    pub fn uri_list(url: &Url) -> Vec<u8> {
        format!("{url}\r\n").into_bytes()
    }
}

pub fn set(app: &AppHandle, data: ClipData) -> Result<(), String> {
    match session::display_server() {
        DisplayServer::Wayland => set_wayland(data),
        DisplayServer::X11 => x11_clipboard::set(app, data),
    }
}

/// wl-clipboard-rs keeps serving the data from a background thread until something else is
/// copied.
fn set_wayland(data: ClipData) -> Result<(), String> {
    let (bytes, mime_type) = match data {
        ClipData::Text(bytes) => (bytes, MimeType::Text),
        ClipData::File(url) => (ClipData::uri_list(&url), MimeType::Specific("text/uri-list".into())),
        ClipData::Bytes { mime, bytes } => (bytes, MimeType::Specific(mime)),
    };
    Options::new()
        .copy_multi(vec![MimeSource { source: Source::Bytes(bytes.into()), mime_type }])
        .map_err(|e| format!("cannot set the clipboard: {e}"))
}
