// The side panel: the app's only window
// =====================================
// Cliplet stays running with this window hidden. Wayland doesn't let apps grab keys, so the user
// binds `cliplet` to a global shortcut in the desktop settings; each press starts a second
// process that only tells the running one to toggle the panel (tauri-plugin-single-instance) and
// exits.
//
// Where layer-shell is supported (KDE Plasma, wlroots compositors), the window is a full-screen
// transparent overlay with exclusive keyboard focus. CSS draws the panel along the right edge,
// and a click on the transparent rest closes it. Elsewhere it is a plain borderless
// always-on-top window, placed by the compositor.

use tauri::{AppHandle, Emitter, Manager, WebviewUrl, WebviewWindow, WebviewWindowBuilder, WindowEvent};

use crate::err;

const LABEL: &str = "panel";
/// Same as `.panel`'s width in App.css.
const WIDTH: f64 = 420.0;

/// Builds the panel window, hidden.
pub fn create(app: &AppHandle) -> tauri::Result<()> {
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
        let height = app
            .primary_monitor()?
            .map_or(800.0, |m| m.size().to_logical::<f64>(m.scale_factor()).height);
        builder = builder.inner_size(WIDTH, height);
    }
    let window = builder.build()?;

    if docked {
        dock(&window.gtk_window()?);
    }

    // Alt+F4 and the like hide the panel; quitting is in Settings.
    let handle = app.clone();
    window.on_window_event(move |event| {
        if let WindowEvent::CloseRequested { api, .. } = event {
            api.prevent_close();
            report(hide(&handle));
        }
    });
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
    window.set_namespace("cliplet");
    window.set_layer(Layer::Overlay);
    for edge in [Edge::Top, Edge::Bottom, Edge::Left, Edge::Right] {
        window.set_anchor(edge, true);
    }
    // -1: don't push other surfaces (panels) away, cover the whole output.
    window.set_exclusive_zone(-1);
    window.set_keyboard_mode(KeyboardMode::Exclusive);
}

fn window(app: &AppHandle) -> Option<WebviewWindow> {
    app.get_webview_window(LABEL)
}

/// The page listens to `panel-shown` and `panel-hidden` to refresh, and to stop polling.
pub fn show(app: &AppHandle) -> tauri::Result<()> {
    let Some(window) = window(app) else { return Ok(()) };
    window.show()?;
    window.set_focus()?;
    window.emit("panel-shown", ())
}

pub fn hide(app: &AppHandle) -> tauri::Result<()> {
    let Some(window) = window(app) else { return Ok(()) };
    window.hide()?;
    window.emit("panel-hidden", ())
}

pub fn toggle(app: &AppHandle) -> tauri::Result<()> {
    match window(app) {
        Some(w) if w.is_visible()? => hide(app),
        _ => show(app),
    }
}

pub fn report(result: tauri::Result<()>) {
    if let Err(e) = result {
        eprintln!("side panel: {e}");
    }
}

/// `invoke("panel_visible")`: asked once when the page loads, as an event sent before that is lost.
#[tauri::command]
pub fn panel_visible(app: AppHandle) -> Result<bool, String> {
    window(&app).map_or(Ok(false), |w| w.is_visible().map_err(err))
}

/// `invoke("hide_panel")`.
#[tauri::command]
pub fn hide_panel(app: AppHandle) -> Result<(), String> {
    hide(&app).map_err(err)
}

/// `invoke("quit")`: stops Cliplet, and with it the cloud sync. The capture daemon keeps running.
#[tauri::command]
pub fn quit(app: AppHandle) {
    app.exit(0);
}
