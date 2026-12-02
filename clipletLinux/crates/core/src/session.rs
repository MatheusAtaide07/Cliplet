//! Which display server the session runs on, so the daemon and the app pick the matching
//! clipboard backend. Only the chosen backend is ever started.

use std::ffi::OsString;

/// Environment variable that forces a backend (`wayland` or `x11`), mainly for testing: for
/// example `CLIPLET_DISPLAY_SERVER=x11` in a Wayland session talks to XWayland.
pub const OVERRIDE_VAR: &str = "CLIPLET_DISPLAY_SERVER";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DisplayServer {
    /// A compositor with the data-control protocol (KDE Plasma, Sway, Hyprland…).
    Wayland,
    /// An X11 session (Xfce, Cinnamon, MATE, KDE on X11…).
    X11,
}

impl DisplayServer {
    pub fn name(self) -> &'static str {
        match self {
            DisplayServer::Wayland => "Wayland",
            DisplayServer::X11 => "X11",
        }
    }
}

/// The current session's display server; see [`detect`] for the rules.
pub fn display_server() -> DisplayServer {
    detect(|name| std::env::var_os(name))
}

/// In order:
/// 1. [`OVERRIDE_VAR`] set to `wayland` or `x11` (any case) wins;
/// 2. `WAYLAND_DISPLAY` set, or `XDG_SESSION_TYPE=wayland` → Wayland (a Wayland session also
///    sets `DISPLAY` for XWayland, so this comes first);
/// 3. `DISPLAY` set → X11;
/// 4. otherwise Wayland, which tries libwayland's default socket and fails with a clear error,
///    as Cliplet always did.
pub fn detect(var: impl Fn(&str) -> Option<OsString>) -> DisplayServer {
    let value = |name: &str| {
        var(name)
            .map(|v| v.to_string_lossy().trim().to_ascii_lowercase())
            .filter(|v| !v.is_empty())
    };
    match value(OVERRIDE_VAR).as_deref() {
        Some("wayland") => return DisplayServer::Wayland,
        Some("x11") => return DisplayServer::X11,
        _ => {}
    }
    if value("WAYLAND_DISPLAY").is_some() || value("XDG_SESSION_TYPE").as_deref() == Some("wayland")
    {
        DisplayServer::Wayland
    } else if value("DISPLAY").is_some() {
        DisplayServer::X11
    } else {
        DisplayServer::Wayland
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn with(vars: &[(&str, &str)]) -> DisplayServer {
        let vars: Vec<(String, OsString)> =
            vars.iter().map(|(k, v)| (k.to_string(), OsString::from(v))).collect();
        detect(|name| vars.iter().find(|(k, _)| k == name).map(|(_, v)| v.clone()))
    }

    #[test]
    fn wayland_session_wins_over_xwayland() {
        assert_eq!(with(&[("WAYLAND_DISPLAY", "wayland-0"), ("DISPLAY", ":0")]), DisplayServer::Wayland);
        assert_eq!(with(&[("XDG_SESSION_TYPE", "wayland"), ("DISPLAY", ":0")]), DisplayServer::Wayland);
    }

    #[test]
    fn x11_session() {
        assert_eq!(with(&[("DISPLAY", ":0")]), DisplayServer::X11);
        assert_eq!(with(&[("DISPLAY", ":0"), ("XDG_SESSION_TYPE", "x11")]), DisplayServer::X11);
        // Empty values count as unset.
        assert_eq!(with(&[("DISPLAY", ":1"), ("WAYLAND_DISPLAY", "")]), DisplayServer::X11);
    }

    #[test]
    fn nothing_set_keeps_the_old_wayland_default() {
        assert_eq!(with(&[]), DisplayServer::Wayland);
    }

    #[test]
    fn override_wins() {
        let wayland_session = [("WAYLAND_DISPLAY", "wayland-0"), ("DISPLAY", ":0")];
        let mut forced = wayland_session.to_vec();
        forced.push((OVERRIDE_VAR, "X11"));
        assert_eq!(with(&forced), DisplayServer::X11);

        assert_eq!(with(&[("DISPLAY", ":0"), (OVERRIDE_VAR, "wayland")]), DisplayServer::Wayland);
        // Unknown values are ignored.
        assert_eq!(with(&[("DISPLAY", ":0"), (OVERRIDE_VAR, "mir")]), DisplayServer::X11);
    }
}
