//! "Open at startup": a desktop file in `$XDG_CONFIG_HOME/autostart` that runs `cliplet --hidden`
//! at login. The file is the setting, so turning it off in the desktop's own settings works too.

use std::{
    fs, io,
    path::{Path, PathBuf},
};

use serde::Serialize;
use tauri::{AppHandle, Manager};

use crate::err;

const FILE: &str = "cliplet.desktop";

fn file(app: &AppHandle) -> Result<PathBuf, String> {
    Ok(app.path().config_dir().map_err(err)?.join("autostart").join(FILE))
}

/// The program to start; for an AppImage, the image rather than its temporary mount.
fn program() -> io::Result<PathBuf> {
    match std::env::var_os("APPIMAGE") {
        Some(image) => Ok(image.into()),
        None => std::env::current_exe(),
    }
}

fn desktop_entry(program: &Path) -> String {
    // Quoted as the Desktop Entry spec asks; `%` starts a field code. Backslashes are escaped
    // twice: for the quoting and for the file's string values.
    let mut exec = String::new();
    for c in program.to_string_lossy().chars() {
        match c {
            '\\' => exec.push_str(r"\\\\"),
            '"' | '`' | '$' => {
                exec.push_str(r"\\");
                exec.push(c);
            }
            '%' => exec.push_str("%%"),
            c => exec.push(c),
        }
    }
    format!(
        "[Desktop Entry]\nType=Application\nName=Cliplet\nComment=Clipboard history panel\n\
         Exec=\"{exec}\" --hidden\nIcon=edit-paste\nTerminal=false\nStartupNotify=false\n"
    )
}

/// Desktops turn an entry off by removing it or adding `Hidden=true`.
fn is_enabled(file: &Path) -> bool {
    fs::read_to_string(file).is_ok_and(|s| !s.lines().any(|l| l.trim() == "Hidden=true"))
}

fn write(file: &Path, program: &Path) -> io::Result<()> {
    if let Some(dir) = file.parent() {
        fs::create_dir_all(dir)?;
    }
    fs::write(file, desktop_entry(program))
}

fn remove(file: &Path) -> io::Result<()> {
    match fs::remove_file(file) {
        Err(e) if e.kind() != io::ErrorKind::NotFound => Err(e),
        _ => Ok(()),
    }
}

/// Points the entry at this program again, in case it was moved since. Called at startup.
pub fn refresh(app: &AppHandle) {
    if tauri::is_dev() {
        return;
    }
    let result = file(app).and_then(|file| {
        let program = program().map_err(err)?;
        if is_enabled(&file) { write(&file, &program).map_err(err) } else { Ok(()) }
    });
    if let Err(e) = result {
        eprintln!("cannot update the autostart entry: {e}");
    }
}

/// `invoke("get_autostart")`. Not `available` in a dev build: it needs the Vite server, so at
/// login it would open an empty panel.
#[derive(Serialize)]
pub struct Autostart {
    available: bool,
    enabled: bool,
}

#[tauri::command]
pub fn get_autostart(app: AppHandle) -> Result<Autostart, String> {
    Ok(Autostart { available: !tauri::is_dev(), enabled: is_enabled(&file(&app)?) })
}

/// `invoke("set_autostart", { enabled })`.
#[tauri::command]
pub fn set_autostart(app: AppHandle, enabled: bool) -> Result<(), String> {
    let file = file(&app)?;
    if !enabled {
        return remove(&file).map_err(err);
    }
    if tauri::is_dev() {
        return Err("Only the built app can open at startup.".into());
    }
    write(&file, &program().map_err(err)?).map_err(err)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn turns_on_and_off() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("autostart").join(FILE);
        assert!(!is_enabled(&file));
        remove(&file).unwrap();

        write(&file, Path::new("/opt/my apps/cliplet")).unwrap();
        assert!(is_enabled(&file));
        let text = fs::read_to_string(&file).unwrap();
        assert!(text.contains("\nExec=\"/opt/my apps/cliplet\" --hidden\n"));

        fs::write(&file, text + "Hidden=true\n").unwrap();
        assert!(!is_enabled(&file));
        remove(&file).unwrap();
        assert!(!file.exists());
    }

    #[test]
    fn escapes_special_characters() {
        assert!(desktop_entry(Path::new("/a/100%$x")).contains(r#"Exec="/a/100%%\\$x" --hidden"#));
    }
}
