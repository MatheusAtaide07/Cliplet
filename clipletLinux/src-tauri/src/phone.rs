//! "Connect a phone": a QR code with the project URL and its secret key, for the scanner in
//! Cliplet for iPhone. The same code as the Mac app's (ClipletCloud/ConnectionCode.swift):
//! `cliplet:connect?v=1&d=` and base64url (no padding) of `{"key":"…","url":"…"}`.
//!
//! The code gives full access to the project, so the user's password is asked first, through
//! polkit. The page only gets the drawing, never the key as text, and removes it after a minute.

use std::collections::HashMap;

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use cliplet_sync::config;
use qrcodegen::{QrCode, QrCodeEcc};
use serde::Serialize;
use tauri::{AppHandle, State};
use zbus::{
    blocking::{Connection, Proxy},
    zvariant::Value,
};

use crate::{Db, cloud_key, err, off_main, panel};

/// Installed with the packages (packaging/app.cliplet.policy): asks for the user's own password
/// and says what for.
const ACTION: &str = "app.cliplet.connect-phone";
/// Always there, for a build run without installing it: asks for an administrator's password,
/// with a generic text. Only the question is used; nothing runs as root.
const FALLBACK_ACTION: &str = "org.freedesktop.policykit.exec";

const ALLOW_INTERACTION: u32 = 1;

fn connection_code(url: &str, key: &str) -> String {
    // In this order, like the Mac app.
    #[derive(Serialize)]
    struct Payload<'a> {
        key: &'a str,
        url: &'a str,
    }
    let json = serde_json::to_vec(&Payload { key, url }).expect("two strings are valid JSON");
    format!("cliplet:connect?v=1&d={}", URL_SAFE_NO_PAD.encode(json))
}

/// A QR code as an SVG path of its dark squares, each 1x1, in a `size` x `size` area. The white
/// border a scanner needs isn't included.
#[derive(Serialize)]
pub struct Drawing {
    size: i32,
    path: String,
}

fn draw(text: &str) -> Result<Drawing, String> {
    let code = QrCode::encode_text(text, QrCodeEcc::Medium).map_err(err)?;
    let size = code.size();
    let mut path = String::new();
    for y in 0..size {
        let mut x = 0;
        while x < size {
            let run = (x..size).take_while(|&i| code.get_module(i, y)).count() as i32;
            if run > 0 {
                path.push_str(&format!("M{x} {y}h{run}v1h-{run}z"));
            }
            x += run.max(1);
        }
    }
    Ok(Drawing { size, path })
}

#[derive(Debug, PartialEq)]
enum Answer {
    Yes,
    /// The user closed the dialog.
    Dismissed,
    No,
}

fn check(conn: &Connection, action: &str, flags: u32) -> zbus::Result<Answer> {
    let polkit = Proxy::new(
        conn,
        "org.freedesktop.PolicyKit1",
        "/org/freedesktop/PolicyKit1/Authority",
        "org.freedesktop.PolicyKit1.Authority",
    )?;
    let me = conn.unique_name().map(|n| n.to_string()).unwrap_or_default();
    let subject = ("system-bus-name", HashMap::from([("name", Value::from(me))]));
    let details: HashMap<&str, &str> = HashMap::new();
    let (authorized, _, details): (bool, bool, HashMap<String, String>) =
        polkit.call("CheckAuthorization", &(subject, action, details, flags, ""))?;
    Ok(if authorized {
        Answer::Yes
    } else if details.contains_key("polkit.dismissed") {
        Answer::Dismissed
    } else {
        Answer::No
    })
}

fn is_not_installed(e: &zbus::Error) -> bool {
    matches!(e, zbus::Error::MethodError(_, Some(message), _) if message.contains("not registered"))
}

/// Asks for the password and waits for the answer.
fn authenticate() -> zbus::Result<Answer> {
    let conn = Connection::system()?;
    match check(&conn, ACTION, ALLOW_INTERACTION) {
        Err(e) if is_not_installed(&e) => check(&conn, FALLBACK_ACTION, ALLOW_INTERACTION),
        answer => answer,
    }
}

/// `invoke("connect_phone")`: the QR code, or null if the user closed the password dialog.
#[tauri::command]
pub async fn connect_phone(app: AppHandle, db: State<'_, Db>) -> Result<Option<Drawing>, String> {
    let url = config::project_url(&*db.lock()?).map_err(err)?;
    let url = url.ok_or("Save the project URL first.")?;
    // As in the Mac app: plain http is only allowed for a Supabase on this machine.
    if url.starts_with("http://") {
        return Err("This project runs on this computer, so a phone can't reach it.".into());
    }
    off_main(move || {
        let key = cloud_key::load()?.ok_or("Save the secret key first.")?;
        // The panel covers the screen and holds the keyboard: out of the dialog's way.
        panel::hide(&app).map_err(err)?;
        let answer = authenticate();
        panel::report(panel::show(&app));
        match answer {
            Ok(Answer::Yes) => draw(&connection_code(&url, &key)).map(Some),
            Ok(Answer::Dismissed) => Ok(None),
            Ok(Answer::No) => Err("The password wasn't accepted, so the code isn't shown.".into()),
            Err(e) => Err(format!("Your password can't be checked on this desktop: {e}")),
        }
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    const URL: &str = "https://abcd1234.supabase.co";

    /// What a camera would read from the drawing, white border included.
    fn scan(drawing: &Drawing) -> String {
        const BORDER: usize = 4;
        const SCALE: usize = 6;
        let mut dark = vec![vec![false; drawing.size as usize]; drawing.size as usize];
        for run in drawing.path.split('M').skip(1) {
            let (x, rest) = run.split_once(' ').unwrap();
            let (y, rest) = rest.split_once('h').unwrap();
            let (width, _) = rest.split_once('v').unwrap();
            let (x, y, width): (usize, usize, usize) =
                (x.parse().unwrap(), y.parse().unwrap(), width.parse().unwrap());
            dark[y][x..x + width].fill(true);
        }
        let side = (dark.len() + 2 * BORDER) * SCALE;
        let mut image = rqrr::PreparedImage::prepare_from_greyscale(side, side, |x, y| {
            let at = |v: usize| (v / SCALE).checked_sub(BORDER);
            let is_dark = at(y)
                .zip(at(x))
                .and_then(|(y, x)| dark.get(y)?.get(x).copied())
                .unwrap_or(false);
            if is_dark { 0 } else { 255 }
        });
        let grids = image.detect_grids();
        assert_eq!(grids.len(), 1);
        grids[0].decode().unwrap().1
    }

    /// Byte for byte what `connectionCode()` in the Mac app gives, which the iPhone app reads.
    #[test]
    fn same_text_as_the_mac_app() {
        // {"key":"sb_secret_a>?","url":"https://abcd1234.supabase.co"} in base64url.
        assert_eq!(
            connection_code(URL, "sb_secret_a>?"),
            "cliplet:connect?v=1&d=eyJrZXkiOiJzYl9zZWNyZXRfYT4_IiwidXJsIjoiaHR0cHM6Ly9hYmNkMTIzNC5zdXBhYmFzZS5jbyJ9"
        );
    }

    /// Also with the longest keys, the legacy ones.
    #[test]
    fn the_drawing_can_be_scanned() {
        let short = format!("sb_secret_{}", "aZ9_-".repeat(8));
        let legacy = format!("eyJhbGciOiJIUzI1NiJ9.eyJyb2xlIjoic2VydmljZV9yb2xlIn0.{}", "x".repeat(160));
        for key in [short, legacy] {
            let code = connection_code(URL, &key);
            assert!(!code.contains("sb_secret"));
            assert_eq!(scan(&draw(&code).unwrap()), code);
        }
    }

    /// Asks polkit without letting it show a dialog.
    #[test]
    #[ignore = "needs polkit"]
    fn polkit_wants_a_password() {
        let conn = Connection::system().unwrap();
        assert_eq!(check(&conn, FALLBACK_ACTION, 0).unwrap(), Answer::No);
        assert!(is_not_installed(&check(&conn, "app.cliplet.no-such-action", 0).unwrap_err()));
    }
}
