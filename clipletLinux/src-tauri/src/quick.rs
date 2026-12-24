// The quick panel: `cliplet --quick`
// ==================================
// A small panel with the last 5 entries, opened by a global shortcut the user binds in the
// desktop settings (Wayland doesn't let apps grab keys themselves). Each press starts a new
// process in this mode; it shows only this panel, never the main window.
//
// Where layer-shell is supported (KDE Plasma, wlroots compositors), the window becomes a
// full-screen transparent overlay with exclusive keyboard focus; the panel itself is drawn by CSS
// on the right edge, and a click on the transparent rest of the screen closes it. Elsewhere it is
// a plain borderless always-on-top window, placed by the compositor, that closes on blur.
//
// Picking an entry hides the panel but keeps the process alive: on Wayland the clipboard data is
// served by the app that set it, so this process waits until something else is copied, and only
// then exits.

use std::sync::mpsc::sync_channel;

use tauri::{AppHandle, Manager, State, WebviewUrl, WebviewWindowBuilder};
use wl_clipboard_rs::copy::Options;

use crate::{Db, clip_mime_source, db, err, now_ms};

pub const LABEL: &str = "quick";

/// Builds and shows the quick panel window.
pub fn open(app: &AppHandle) -> tauri::Result<()> {
    let docked = gtk_layer_shell::is_supported();
    // The page reads `docked` to choose between the overlay layout and the floating one.
    let url = WebviewUrl::App(format!("index.html?docked={}", u8::from(docked)).into());

    let mut builder = WebviewWindowBuilder::new(app, LABEL, url)
        .title("Cliplet")
        .visible(false)
        .decorations(false)
        .transparent(true)
        .skip_taskbar(true)
        .always_on_top(true)
        .resizable(false);
    if !docked {
        builder = builder.inner_size(380.0, 440.0).center().focused(true);
    }
    let window = builder.build()?;

    if docked {
        dock(&window.gtk_window()?);
    }
    window.show()?;
    window.set_focus()?;
    Ok(())
}

/// Turns the GTK window into a full-screen layer-shell overlay that takes the keyboard.
/// Must run before the window is mapped; it is unrealized first in case GTK already created its
/// Wayland surface (layer-shell can only be set up on a fresh one).
fn dock(window: &gtk::ApplicationWindow) {
    use gtk::prelude::WidgetExt;
    use gtk_layer_shell::{Edge, KeyboardMode, Layer, LayerShell};

    if window.is_realized() {
        window.unrealize();
    }
    window.init_layer_shell();
    window.set_namespace("cliplet-quick");
    window.set_layer(Layer::Overlay);
    for edge in [Edge::Top, Edge::Bottom, Edge::Left, Edge::Right] {
        window.set_anchor(edge, true);
    }
    // -1: don't push other surfaces (panels) away, cover the whole output.
    window.set_exclusive_zone(-1);
    window.set_keyboard_mode(KeyboardMode::Exclusive);
}

/// `invoke("quick_pick", { id })`: puts the entry on the clipboard, moves it to the top of the
/// history and hides the panel. The process keeps serving the clipboard until another app
/// replaces it, then exits.
#[tauri::command]
pub fn quick_pick(app: AppHandle, db: State<Db>, id: String) -> Result<(), String> {
    let source = clip_mime_source(&*db.lock()?, &id)?;

    // The copy is prepared on the serving thread (it isn't Send); its result comes back here
    // so a failure can still be shown in the panel.
    let (tx, rx) = sync_channel(1);
    let exit_app = app.clone();
    std::thread::Builder::new()
        .name("clipboard".into())
        .spawn(move || {
            let mut options = Options::new();
            options.foreground(true);
            match options.prepare_copy_multi(vec![source]) {
                Ok(prepared) => {
                    let _ = tx.send(Ok(()));
                    // Blocks until someone else copies something.
                    if let Err(e) = prepared.serve() {
                        eprintln!("clipboard serving stopped: {e}");
                    }
                    exit_app.exit(0);
                }
                Err(e) => {
                    let _ = tx.send(Err(format!("cannot set the clipboard: {e}")));
                }
            }
        })
        .map_err(err)?;
    rx.recv().map_err(err)??;

    if let Some(window) = app.get_webview_window(LABEL) {
        window.hide().map_err(err)?;
    }
    db::touch(&*db.lock()?, &id, now_ms()).map_err(err)
}

/// `invoke("quick_close")`: closes the panel without picking anything.
#[tauri::command]
pub fn quick_close(app: AppHandle) {
    app.exit(0);
}
