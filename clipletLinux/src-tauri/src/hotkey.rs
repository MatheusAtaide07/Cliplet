//! The global shortcut that opens and closes the panel, set in Settings.
//!
//! Wayland apps can't grab keys, but on KDE Plasma the shortcut service (KGlobalAccel, part of
//! KWin) does it for them over D-Bus: it saves the shortcut, also lists it in System Settings,
//! and sends a signal when it is pressed. Without that service (other desktops), the user binds
//! the `cliplet` command in their compositor instead.
//!
//! Keys are Qt key codes: one key plus modifier bits (src/hotkey.js converts them).

use tauri::AppHandle;
use zbus::{
    blocking::{Connection, Proxy},
    zvariant::OwnedObjectPath,
};

use crate::{err, panel};

const SERVICE: &str = "org.kde.kglobalaccel";
const COMPONENT: &str = "cliplet";
const ACTION: &str = "toggle";
/// Component, action, and their names as shown in System Settings.
const ID: [&str; 4] = [COMPONENT, ACTION, "Cliplet", "Open or close the panel"];

// KGlobalAccel's SetShortcutFlag.
const SET_PRESENT: u32 = 2;
/// Use the keys given, not the saved ones.
const NO_AUTOLOADING: u32 = 4;

/// A Qt key sequence: up to four key presses in a row. Cliplet uses one.
type Sequence = (Vec<i32>,);
/// Action, component and context, each as unique and shown name; then keys and default keys.
type ShortcutInfo = (String, String, String, String, String, String, Vec<i32>, Vec<i32>);

fn service(conn: &Connection) -> zbus::Result<Proxy<'static>> {
    Proxy::new(conn, SERVICE, "/kglobalaccel", "org.kde.KGlobalAccel")
}

fn sequence(key: i32) -> Sequence {
    (vec![key, 0, 0, 0],)
}

fn first_key(sequences: &[Sequence]) -> Option<i32> {
    sequences.first()?.0.first().copied().filter(|k| *k != 0)
}

/// Registers the shortcut saved earlier, if any, and toggles the panel when it is pressed.
/// Runs on its own thread while the app does.
pub fn listen(app: AppHandle) {
    let spawned = std::thread::Builder::new().name("hotkey".into()).spawn(move || {
        if let Err(e) = wait_for_presses(|| panel::report(panel::toggle(&app))) {
            eprintln!("no global shortcut from the app on this desktop: {e}");
        }
    });
    if let Err(e) = spawned {
        eprintln!("global shortcut disabled, cannot start its thread: {e}");
    }
}

fn wait_for_presses(on_press: impl Fn()) -> zbus::Result<()> {
    let conn = Connection::session()?;
    let service = service(&conn)?;
    service.call::<_, _, ()>("doRegister", &(ID.as_slice(),))?;
    // No keys given and autoloading on: restores the saved ones.
    let none: Vec<Sequence> = vec![];
    service.call::<_, _, Vec<Sequence>>("setShortcutKeys", &(ID.as_slice(), none, SET_PRESENT))?;

    let path: OwnedObjectPath = service.call("getComponent", &(COMPONENT,))?;
    let component = Proxy::new(&conn, SERVICE, path, "org.kde.kglobalaccel.Component")?;
    for signal in component.receive_signal("globalShortcutPressed")? {
        let (_, action, _): (String, String, i64) = signal.body().deserialize()?;
        if action == ACTION {
            on_press();
        }
    }
    Ok(())
}

/// Called when the app quits: frees the keys for other apps, but keeps them saved.
pub fn release() {
    if let Ok(service) = Connection::session().and_then(|c| service(&c)) {
        let _ = service.call::<_, _, ()>("setInactive", &(ID.as_slice(),));
    }
}

fn current() -> zbus::Result<Option<i32>> {
    let keys: Vec<Sequence> = service(&Connection::session()?)?.call("shortcutKeys", &(ID.as_slice(),))?;
    Ok(first_key(&keys))
}

/// Sets the shortcut, or removes it (`None`).
fn set(key: Option<i32>) -> Result<Option<i32>, String> {
    let conn = Connection::session().map_err(err)?;
    let service = service(&conn).map_err(err)?;
    if let Some(key) = key {
        // Not `globalShortcutAvailable`: it also says no when Cliplet itself has the shortcut.
        const EQUAL: (i32,) = (0,);
        let users: Vec<ShortcutInfo> =
            service.call("globalShortcutsByKey", &(sequence(key), EQUAL)).map_err(err)?;
        if let Some((_, action, _, component, ..)) = users.iter().find(|u| u.2 != COMPONENT) {
            return Err(format!("Already used by {component}: {action}."));
        }
    }
    let keys: Vec<Sequence> = key.map(sequence).into_iter().collect();
    let saved: Vec<Sequence> = service
        .call("setShortcutKeys", &(ID.as_slice(), keys, SET_PRESENT | NO_AUTOLOADING))
        .map_err(err)?;
    let saved = first_key(&saved);
    if saved != key {
        return Err("The desktop did not accept this shortcut. Try another one.".into());
    }
    Ok(saved)
}

/// `invoke("get_hotkey")`: `{ supported, key }`, with `key` null when none is set.
#[derive(serde::Serialize)]
pub struct Hotkey {
    supported: bool,
    key: Option<i32>,
}

#[tauri::command]
pub async fn get_hotkey() -> Result<Hotkey, String> {
    crate::off_main(|| {
        Ok(match current() {
            Ok(key) => Hotkey { supported: true, key },
            Err(_) => Hotkey { supported: false, key: None },
        })
    })
    .await
}

/// `invoke("set_hotkey", { key })`: a Qt key code, or null to remove the shortcut.
#[tauri::command]
pub async fn set_hotkey(key: Option<i32>) -> Result<Option<i32>, String> {
    crate::off_main(move || set(key)).await
}

#[cfg(test)]
mod tests {
    use std::{sync::mpsc, time::Duration};

    use super::*;

    const META: i32 = 0x1000_0000;
    const SHIFT: i32 = 0x0200_0000;

    /// Changes the shortcuts of the session it runs in, so use a private one:
    /// `dbus-run-session kwin_wayland --virtual --exit-with-session "cargo test ... --ignored"`.
    #[test]
    #[ignore = "needs a private KWin session"]
    fn sets_presses_and_removes() {
        let (tx, rx) = mpsc::channel();
        std::thread::spawn(move || wait_for_presses(|| tx.send(()).unwrap()).unwrap());
        std::thread::sleep(Duration::from_secs(1));
        assert_eq!(current().unwrap(), None);

        let key = META | SHIFT | 'V' as i32;
        assert_eq!(set(Some(key)), Ok(Some(key)));
        assert_eq!(current().unwrap(), Some(key));
        // Setting the same one again is not a conflict with itself.
        assert_eq!(set(Some(key)), Ok(Some(key)));

        let conn = Connection::session().unwrap();
        let component =
            Proxy::new(&conn, SERVICE, "/component/cliplet", "org.kde.kglobalaccel.Component").unwrap();
        component.call::<_, _, ()>("invokeShortcut", &(ACTION,)).unwrap();
        rx.recv_timeout(Duration::from_secs(3)).expect("no signal for the shortcut");

        let other = ["other", "thing", "Other App", "Do a thing"];
        let service = service(&conn).unwrap();
        service.call::<_, _, ()>("doRegister", &(other.as_slice(),)).unwrap();
        let taken = META | SHIFT | 'J' as i32;
        service
            .call::<_, _, Vec<Sequence>>(
                "setShortcutKeys",
                &(other.as_slice(), vec![sequence(taken)], SET_PRESENT | NO_AUTOLOADING),
            )
            .unwrap();
        assert_eq!(set(Some(taken)), Err("Already used by Other App: Do a thing.".into()));
        assert_eq!(current().unwrap(), Some(key), "a refused shortcut must keep the old one");

        // Quitting keeps it saved, and the next start restores it.
        release();
        std::thread::spawn(|| wait_for_presses(|| {}));
        std::thread::sleep(Duration::from_secs(1));
        assert_eq!(current().unwrap(), Some(key));

        assert_eq!(set(None), Ok(None));
        assert_eq!(current().unwrap(), None);
    }
}
