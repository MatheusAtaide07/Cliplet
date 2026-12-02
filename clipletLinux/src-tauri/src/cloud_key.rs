//! The user's API key for the cloud database.
//!
//! It is a credential, so it is kept in the desktop's secret store (Secret Service: KWallet on
//! KDE, GNOME Keyring elsewhere), never in the SQLite file. The UI can save or remove it but
//! never reads it back: it only learns whether a key is saved, where, and its last characters.
//! The sync code will read it here with [`load`].
//!
//! Some setups have no Secret Service provider at all (a bare Sway or Hyprland, for example).
//! There, and only if the user agrees in Settings, the key goes to a file only they can read:
//! `$XDG_CONFIG_HOME/cliplet/cloud-api-key`, mode 0600 in a 0700 folder. It is not encrypted,
//! so it protects against other users on the machine but not against someone who gets the disk
//! (unless the disk itself is encrypted) or a backup of it. A locked keyring or a dismissed
//! unlock prompt never leads to the file: the keyring exists, the user just said no.
//!
//! When the keyring is reachable and a key file exists, the file was written while there was no
//! keyring (saving to the keyring always deletes the file), so it holds the newest key: it is
//! moved into the keyring and deleted.

use std::{
    fs::{self, DirBuilder, File, OpenOptions, Permissions},
    io::{self, Read, Write},
    os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

use cliplet_core::paths;
use keyring::{Entry, Error};
use serde::Serialize;

const SERVICE: &str = "cliplet";
const ACCOUNT: &str = "cloud-api-key";
const MAX_LEN: usize = 4096;

/// D-Bus errors meaning nothing provides the Secret Service: no provider owns or can be started
/// for `org.freedesktop.secrets`, or there is no session bus at all.
const NO_PROVIDER: &[&str] = &[
    "org.freedesktop.DBus.Error.ServiceUnknown",
    "org.freedesktop.DBus.Error.NameHasNoOwner",
    "org.freedesktop.DBus.Error.NoServer",
    "org.freedesktop.DBus.Error.FileNotFound",
    "org.freedesktop.DBus.Error.NotSupported",
];
/// Prefix of the errors for a provider that is installed but failed to start.
const SPAWN_FAILED: &str = "org.freedesktop.DBus.Error.Spawn.";

/// Where the key is kept.
#[derive(Debug, Clone, Copy, Serialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Backend {
    Keyring,
    File,
}

/// What the Settings dialog shows about the saved key.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct KeyStatus {
    pub saved: bool,
    /// Last 4 characters, only for keys long enough that this gives nothing useful away.
    pub ends_with: Option<String>,
    pub stored_in: Option<Backend>,
    /// The key file, when the key is in it or would go there (no keyring).
    pub file_path: Option<String>,
    /// False when there is no Secret Service provider, so only the file can hold the key.
    pub keyring_available: bool,
    /// A key file that can't be used (readable by others, a symlink, bad contents...). Shown
    /// as an error; saving a key replaces the file and removing the key deletes it.
    pub problem: Option<String>,
}

/// Why `set_cloud_key` failed. Serialized as `{ code, message }` for the UI.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(tag = "code", rename_all = "snake_case")]
pub enum SaveError {
    /// No keyring, and the user hasn't agreed to the file yet.
    KeyringUnavailable { message: String },
    Failed { message: String },
}

impl From<String> for SaveError {
    fn from(message: String) -> Self {
        SaveError::Failed { message }
    }
}

/// A keyring error, sorted by what Cliplet does about it.
#[derive(Debug, PartialEq, Eq)]
enum KrError {
    /// No Secret Service provider: the key file may be used instead.
    Unavailable(String),
    /// Anything else, including a locked keyring or a dismissed prompt: shown to the user.
    Other(String),
}

fn classify(e: Error) -> KrError {
    if let Error::PlatformFailure(inner) = &e
        && inner
            .downcast_ref::<dbus_secret_service::Error>()
            .is_some_and(provider_missing)
    {
        return KrError::Unavailable(e.to_string());
    }
    KrError::Other(describe(e))
}

fn provider_missing(e: &dbus_secret_service::Error) -> bool {
    match e {
        dbus_secret_service::Error::Unavailable => true,
        dbus_secret_service::Error::Dbus(d) => d
            .name()
            .is_some_and(|n| NO_PROVIDER.contains(&n) || n.starts_with(SPAWN_FAILED)),
        _ => false,
    }
}

fn describe(e: Error) -> String {
    match e {
        Error::NoStorageAccess(_) => format!(
            "The system keyring is locked or the unlock request was dismissed ({e}). Unlock it \
             and try again."
        ),
        Error::PlatformFailure(_) => format!("The system keyring failed ({e})."),
        e => e.to_string(),
    }
}

/// The keyring operations Cliplet uses, so the rules in [`Store`] can be tested without D-Bus.
trait SecretStore {
    fn get(&self) -> Result<Option<String>, KrError>;
    fn set(&self, key: &str) -> Result<(), KrError>;
    /// Deleting a key that isn't there succeeds.
    fn delete(&self) -> Result<(), KrError>;
}

/// The real Secret Service.
struct SystemKeyring;

impl SystemKeyring {
    fn entry() -> Result<Entry, KrError> {
        Entry::new(SERVICE, ACCOUNT).map_err(classify)
    }
}

impl SecretStore for SystemKeyring {
    fn get(&self) -> Result<Option<String>, KrError> {
        match Self::entry()?.get_password() {
            Ok(k) => Ok(Some(k)),
            Err(Error::NoEntry) => Ok(None),
            Err(e) => Err(classify(e)),
        }
    }

    fn set(&self, key: &str) -> Result<(), KrError> {
        Self::entry()?.set_password(key).map_err(classify)
    }

    fn delete(&self) -> Result<(), KrError> {
        match Self::entry()?.delete_credential() {
            Ok(()) | Err(Error::NoEntry) => Ok(()),
            Err(e) => Err(classify(e)),
        }
    }
}

/// The key, where it is, and whether there is a keyring.
struct Found {
    key: Option<String>,
    stored_in: Option<Backend>,
    keyring_available: bool,
}

/// Why [`Store::find`] has no answer.
enum FindError {
    /// The keyring is there but failed (locked, dismissed prompt...).
    Keyring(String),
    /// The key file exists but can't be used. Says what is known besides.
    File {
        message: String,
        keyring_available: bool,
        /// What the keyring holds, if it was reachable.
        in_keyring: Option<String>,
    },
}

impl From<FindError> for String {
    fn from(e: FindError) -> String {
        match e {
            FindError::Keyring(m) | FindError::File { message: m, .. } => m,
        }
    }
}

/// The keyring plus the fallback file.
struct Store<S> {
    keyring: S,
    file: PathBuf,
}

fn system() -> Store<SystemKeyring> {
    Store {
        keyring: SystemKeyring,
        file: paths::config_dir().join(paths::CLOUD_KEY_FILE),
    }
}

impl<S: SecretStore> Store<S> {
    /// Where the key is. A key file that exists but can't be used is an error even when the
    /// keyring has a key: the file would be the newer one, so neither can be trusted.
    fn find(&self) -> Result<Found, FindError> {
        let in_keyring = match self.keyring.get() {
            Ok(k) => k,
            Err(KrError::Unavailable(_)) => {
                let key = read_key_file(&self.file).map_err(|message| FindError::File {
                    message,
                    keyring_available: false,
                    in_keyring: None,
                })?;
                return Ok(Found {
                    stored_in: key.is_some().then_some(Backend::File),
                    key,
                    keyring_available: false,
                });
            }
            Err(KrError::Other(m)) => return Err(FindError::Keyring(m)),
        };
        let from_file = match read_key_file(&self.file) {
            Ok(k) => k,
            Err(message) => {
                return Err(FindError::File { message, keyring_available: true, in_keyring });
            }
        };
        let Some(from_file) = from_file else {
            return Ok(Found {
                stored_in: in_keyring.is_some().then_some(Backend::Keyring),
                key: in_keyring,
                keyring_available: true,
            });
        };
        // A keyring is here now but the key was saved to the file without one: move it in.
        let stored_in = match self.keyring.set(&from_file) {
            Ok(()) => {
                if let Err(e) = delete_key_file(&self.file) {
                    eprintln!(
                        "cloud key moved to the keyring, but {} could not be deleted: {e}",
                        self.file.display()
                    );
                }
                Backend::Keyring
            }
            Err(KrError::Unavailable(m) | KrError::Other(m)) => {
                eprintln!("cannot move the cloud key file into the keyring: {m}");
                Backend::File
            }
        };
        Ok(Found { key: Some(from_file), stored_in: Some(stored_in), keyring_available: true })
    }

    /// Fails only when the keyring itself does. A bad key file is reported in `problem`, with
    /// the rest of the status still filled in, so the UI knows whether to offer the keyring or
    /// the file for a new key.
    fn status(&self) -> Result<KeyStatus, String> {
        match self.find() {
            Ok(f) => Ok(self.status_of(f.key.as_deref(), f.stored_in, f.keyring_available)),
            Err(FindError::File { message, keyring_available, in_keyring }) => {
                let stored_in = in_keyring.is_some().then_some(Backend::Keyring);
                let mut st = self.status_of(in_keyring.as_deref(), stored_in, keyring_available);
                // The UI points at the file to fix or replace.
                st.file_path = Some(self.file.display().to_string());
                st.problem = Some(message);
                Ok(st)
            }
            Err(FindError::Keyring(m)) => Err(m),
        }
    }

    /// Saves to the keyring, or to the file when there is none and `allow_file` is set.
    fn save(&self, key: &str, allow_file: bool) -> Result<KeyStatus, SaveError> {
        let key = clean(key)?;
        match self.keyring.set(&key) {
            Ok(()) => {
                // The file would otherwise be taken for a newer key and keep a plain-text copy.
                delete_key_file(&self.file).map_err(|e| {
                    format!(
                        "The key was saved to the system keyring, but the old key file {} could \
                         not be deleted ({e}). Delete it yourself.",
                        self.file.display()
                    )
                })?;
                Ok(self.status_of(Some(&key), Some(Backend::Keyring), true))
            }
            Err(KrError::Unavailable(_)) if allow_file => {
                write_key_file(&self.file, &key)?;
                Ok(self.status_of(Some(&key), Some(Backend::File), false))
            }
            Err(KrError::Unavailable(m)) => Err(SaveError::KeyringUnavailable {
                message: format!(
                    "No system keyring was found ({m}). The key can be saved in a file only you \
                     can read instead."
                ),
            }),
            Err(KrError::Other(message)) => Err(SaveError::Failed { message }),
        }
    }

    /// Removes the key from the keyring and the file, whichever has it.
    fn remove(&self) -> Result<KeyStatus, String> {
        let (keyring, keyring_available) = match self.keyring.delete() {
            Ok(()) => (Ok(()), true),
            Err(KrError::Unavailable(_)) => (Ok(()), false),
            Err(KrError::Other(m)) => (Err(m), true),
        };
        // Deleted even when the keyring failed, so the plain-text copy never outlives a removal.
        let file = delete_key_file(&self.file)
            .map_err(|e| format!("Cannot delete the key file {}: {e}", self.file.display()));
        keyring.and(file)?;
        Ok(self.status_of(None, None, keyring_available))
    }

    fn status_of(
        &self,
        key: Option<&str>,
        stored_in: Option<Backend>,
        keyring_available: bool,
    ) -> KeyStatus {
        let ends_with = key.and_then(|k| {
            let chars: Vec<char> = k.chars().collect();
            (chars.len() >= 16).then(|| chars[chars.len() - 4..].iter().collect())
        });
        let shows_file = stored_in == Some(Backend::File) || !keyring_available;
        KeyStatus {
            saved: key.is_some(),
            ends_with,
            stored_in,
            file_path: shows_file.then(|| self.file.display().to_string()),
            keyring_available,
            problem: None,
        }
    }
}

/// The saved key, if any. For the sync code; not exposed to the UI.
#[allow(dead_code)]
pub fn load() -> Result<Option<String>, String> {
    Ok(system().find().map_err(String::from)?.key)
}

pub fn status() -> Result<KeyStatus, String> {
    system().status()
}

/// Checks and trims what the user pasted.
pub fn clean(key: &str) -> Result<String, String> {
    let key = key.trim();
    if key.is_empty() {
        return Err("Paste your API key first.".into());
    }
    if key.len() > MAX_LEN {
        return Err(format!("That is too long for an API key ({MAX_LEN} characters at most)."));
    }
    if key.chars().any(char::is_whitespace) {
        return Err("API keys can't contain spaces or line breaks.".into());
    }
    Ok(key.to_string())
}

pub fn save(key: &str, allow_file: bool) -> Result<KeyStatus, SaveError> {
    system().save(key, allow_file)
}

pub fn remove() -> Result<KeyStatus, String> {
    system().remove()
}

/// Reads the key file. `None` when there is none. Refuses a symlink, something that isn't a
/// regular file, a file owned by someone else, or one other users can read, like ssh does.
fn read_key_file(path: &Path) -> Result<Option<String>, String> {
    let shown = path.display();
    // O_NONBLOCK so a FIFO planted there can't hang the open; it is rejected just below.
    let file = match OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC)
        .open(path)
    {
        Ok(f) => f,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) if e.raw_os_error() == Some(libc::ELOOP) => {
            return Err(format!(
                "The key file {shown} is a symbolic link. Cliplet only reads the key from a \
                 regular file; delete it and save the key again."
            ));
        }
        Err(e) => return Err(format!("Cannot open the key file {shown}: {e}")),
    };
    let meta = file
        .metadata()
        .map_err(|e| format!("Cannot read the key file {shown}: {e}"))?;
    if !meta.file_type().is_file() {
        return Err(format!("The key file {shown} is not a regular file. Delete it."));
    }
    // SAFETY: geteuid has no preconditions and cannot fail.
    if meta.uid() != unsafe { libc::geteuid() } {
        return Err(format!("The key file {shown} belongs to another user. Delete it."));
    }
    if meta.mode() & 0o077 != 0 {
        return Err(format!(
            "The key file {shown} can be read by other users, so Cliplet won't use it. Run \
             `chmod 600 {shown}`, or delete it and save the key again."
        ));
    }
    // The key plus its newline; one byte more means it's too long.
    let limit = MAX_LEN + 1;
    let mut buf = Vec::new();
    file.take(limit as u64 + 1)
        .read_to_end(&mut buf)
        .map_err(|e| format!("Cannot read the key file {shown}: {e}"))?;
    if buf.len() > limit {
        return Err(format!(
            "The key file {shown} is too long for an API key ({MAX_LEN} characters at most)."
        ));
    }
    let text = String::from_utf8(buf)
        .map_err(|_| format!("The key file {shown} is not valid text. Delete it."))?;
    if text.trim().is_empty() {
        return Err(format!("The key file {shown} is empty. Delete it or save the key again."));
    }
    clean(&text)
        .map(Some)
        .map_err(|e| format!("The key file {shown} doesn't hold a valid key: {e}"))
}

/// Writes the key file atomically: a 0600 temp file in a 0700 folder, synced, then renamed.
fn write_key_file(path: &Path, key: &str) -> Result<(), String> {
    let fail = |e: io::Error| format!("Cannot write the key file {}: {e}", path.display());
    let dir = path.parent().ok_or_else(|| fail(io::ErrorKind::InvalidInput.into()))?;
    if let Some(parent) = dir.parent() {
        fs::create_dir_all(parent).map_err(fail)?;
    }
    match DirBuilder::new().mode(0o700).create(dir) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
        Err(e) => return Err(fail(e)),
    }
    // Also for a folder that existed with looser permissions.
    fs::set_permissions(dir, Permissions::from_mode(0o700)).map_err(fail)?;

    let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("key");
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_nanos());
    let tmp = dir.join(format!(".{name}.{}.{nanos}.tmp", std::process::id()));
    let written = (|| {
        let mut f = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
            .open(&tmp)?;
        f.write_all(key.as_bytes())?;
        f.write_all(b"\n")?;
        f.sync_all()?;
        fs::rename(&tmp, path)?;
        // Makes the rename itself survive a crash.
        File::open(dir)?.sync_all()
    })();
    if written.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    written.map_err(fail)
}

fn delete_key_file(path: &Path) -> io::Result<()> {
    match fs::remove_file(path) {
        Err(e) if e.kind() != io::ErrorKind::NotFound => Err(e),
        _ => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    use std::cell::{Cell, RefCell};

    use super::*;

    #[derive(Debug, Clone, Copy, PartialEq)]
    enum Mode {
        Works,
        /// No Secret Service provider.
        Missing,
        /// Locked, or the unlock prompt was dismissed.
        Locked,
    }

    /// An in-memory keyring that can be switched between working, missing and locked.
    struct FakeKeyring {
        mode: Cell<Mode>,
        key: RefCell<Option<String>>,
    }

    impl FakeKeyring {
        fn check(&self) -> Result<(), KrError> {
            match self.mode.get() {
                Mode::Works => Ok(()),
                Mode::Missing => Err(KrError::Unavailable("no provider".into())),
                Mode::Locked => Err(KrError::Other("locked".into())),
            }
        }
    }

    impl SecretStore for FakeKeyring {
        fn get(&self) -> Result<Option<String>, KrError> {
            self.check()?;
            Ok(self.key.borrow().clone())
        }
        fn set(&self, key: &str) -> Result<(), KrError> {
            self.check()?;
            *self.key.borrow_mut() = Some(key.into());
            Ok(())
        }
        fn delete(&self) -> Result<(), KrError> {
            self.check()?;
            *self.key.borrow_mut() = None;
            Ok(())
        }
    }

    const KEY: &str = "sk_live_0123456789abWXYZ";

    /// A store whose key file is `<tmp>/cliplet/cloud-api-key` (the folder doesn't exist yet).
    fn store(mode: Mode) -> (tempfile::TempDir, Store<FakeKeyring>) {
        let tmp = tempfile::tempdir().unwrap();
        let file = tmp.path().join("cliplet").join(paths::CLOUD_KEY_FILE);
        let keyring = FakeKeyring { mode: Cell::new(mode), key: RefCell::new(None) };
        (tmp, Store { keyring, file })
    }

    fn mode_of(p: &Path) -> u32 {
        fs::metadata(p).unwrap().mode() & 0o777
    }

    fn platform(e: dbus_secret_service::Error) -> Error {
        Error::PlatformFailure(Box::new(e))
    }

    fn dbus_error(name: &str) -> Error {
        platform(dbus_secret_service::Error::Dbus(dbus::Error::new_custom(name, "test")))
    }

    #[test]
    fn clean_rejects_bad_input() {
        assert_eq!(clean("  abc123  ").unwrap(), "abc123");
        assert!(clean("   ").is_err());
        assert!(clean("abc 123").is_err());
        assert!(clean("abc\n123").is_err());
        assert!(clean(&"x".repeat(MAX_LEN + 1)).is_err());
    }

    #[test]
    fn missing_provider_is_unavailable() {
        for name in NO_PROVIDER {
            assert!(matches!(classify(dbus_error(name)), KrError::Unavailable(_)), "{name}");
        }
        let spawn = dbus_error("org.freedesktop.DBus.Error.Spawn.ChildExited");
        assert!(matches!(classify(spawn), KrError::Unavailable(_)));
        let unavailable = platform(dbus_secret_service::Error::Unavailable);
        assert!(matches!(classify(unavailable), KrError::Unavailable(_)));
    }

    #[test]
    fn other_keyring_errors_never_fall_back() {
        // A provider that is there but slow or broken.
        for name in ["org.freedesktop.DBus.Error.NoReply", "org.freedesktop.DBus.Error.TimedOut"] {
            assert!(matches!(classify(dbus_error(name)), KrError::Other(_)), "{name}");
        }
        for e in [
            Error::NoStorageAccess(Box::new(dbus_secret_service::Error::Locked)),
            Error::NoStorageAccess(Box::new(dbus_secret_service::Error::Prompt)),
            platform(dbus_secret_service::Error::Parse),
            Error::PlatformFailure(Box::new(io::Error::other("not a D-Bus error"))),
        ] {
            assert!(matches!(classify(e), KrError::Other(_)));
        }
    }

    #[test]
    fn status_hides_short_keys() {
        let (_tmp, s) = store(Mode::Works);
        let none = s.status_of(None, None, true);
        assert_eq!(
            none,
            KeyStatus {
                saved: false,
                ends_with: None,
                stored_in: None,
                file_path: None,
                keyring_available: true,
                problem: None,
            }
        );
        assert_eq!(s.status_of(Some("short"), Some(Backend::Keyring), true).ends_with, None);
        assert_eq!(
            s.status_of(Some(KEY), Some(Backend::Keyring), true).ends_with.as_deref(),
            Some("WXYZ")
        );
    }

    #[test]
    fn saves_to_the_keyring_when_there_is_one() {
        let (_tmp, s) = store(Mode::Works);
        let st = s.save(&format!("  {KEY}\n"), false).unwrap();
        assert_eq!(st.stored_in, Some(Backend::Keyring));
        assert_eq!(st.file_path, None);
        assert_eq!(s.keyring.key.borrow().as_deref(), Some(KEY));
        assert!(!s.file.exists());
        assert_eq!(s.status().unwrap(), st);
    }

    #[test]
    fn no_keyring_asks_before_using_the_file() {
        let (_tmp, s) = store(Mode::Missing);
        let st = s.status().unwrap();
        assert!(!st.saved && !st.keyring_available);
        assert_eq!(st.file_path.as_deref(), Some(s.file.to_str().unwrap()));

        let err = s.save(KEY, false).unwrap_err();
        assert!(matches!(err, SaveError::KeyringUnavailable { .. }));
        assert!(!s.file.exists() && !s.file.parent().unwrap().exists());
    }

    #[test]
    fn no_keyring_saves_to_a_private_file() {
        let (_tmp, s) = store(Mode::Missing);
        let st = s.save(KEY, true).unwrap();
        assert_eq!(st.stored_in, Some(Backend::File));
        assert!(!st.keyring_available);
        assert_eq!(st.ends_with.as_deref(), Some("WXYZ"));
        assert_eq!(mode_of(&s.file), 0o600);
        assert_eq!(mode_of(s.file.parent().unwrap()), 0o700);
        assert_eq!(fs::read_to_string(&s.file).unwrap(), format!("{KEY}\n"));
        // No temp files left behind.
        assert_eq!(fs::read_dir(s.file.parent().unwrap()).unwrap().count(), 1);

        let found = s.find().ok().unwrap();
        assert_eq!(found.key.as_deref(), Some(KEY));
        assert_eq!(s.status().unwrap(), st);

        // Replacing it keeps the permissions.
        s.save("sk_live_9999999999999999", true).unwrap();
        assert_eq!(s.find().ok().unwrap().key.as_deref(), Some("sk_live_9999999999999999"));
        assert_eq!(mode_of(&s.file), 0o600);
    }

    #[test]
    fn file_folder_is_tightened() {
        let (_tmp, s) = store(Mode::Missing);
        let dir = s.file.parent().unwrap();
        fs::create_dir(dir).unwrap();
        fs::set_permissions(dir, Permissions::from_mode(0o755)).unwrap();
        s.save(KEY, true).unwrap();
        assert_eq!(mode_of(dir), 0o700);
    }

    #[test]
    fn locked_keyring_never_writes_the_file() {
        let (_tmp, s) = store(Mode::Locked);
        let err = s.save(KEY, true).unwrap_err();
        assert_eq!(err, SaveError::Failed { message: "locked".into() });
        assert!(!s.file.exists());
        assert!(s.status().is_err());
    }

    #[test]
    fn saving_to_the_keyring_deletes_an_old_file() {
        let (_tmp, s) = store(Mode::Missing);
        s.save(KEY, true).unwrap();
        s.keyring.mode.set(Mode::Works);
        s.save("sk_live_newnewnewnewnewnew", false).unwrap();
        assert!(!s.file.exists());
        assert_eq!(s.keyring.key.borrow().as_deref(), Some("sk_live_newnewnewnewnewnew"));
    }

    #[test]
    fn file_moves_into_a_keyring_that_appears() {
        let (_tmp, s) = store(Mode::Missing);
        s.save(KEY, true).unwrap();
        // An older key already in the keyring: the file is newer and wins.
        s.keyring.mode.set(Mode::Works);
        *s.keyring.key.borrow_mut() = Some("sk_live_olderolderolder".into());

        let st = s.status().unwrap();
        assert_eq!(st.stored_in, Some(Backend::Keyring));
        assert_eq!(st.file_path, None);
        assert_eq!(s.keyring.key.borrow().as_deref(), Some(KEY));
        assert!(!s.file.exists());
    }

    #[test]
    fn remove_clears_keyring_and_file() {
        let (_tmp, s) = store(Mode::Missing);
        s.save(KEY, true).unwrap();
        let st = s.remove().unwrap();
        assert!(!st.saved && !st.keyring_available);
        assert!(!s.file.exists());

        s.keyring.mode.set(Mode::Works);
        s.save(KEY, false).unwrap();
        assert!(!s.remove().unwrap().saved);
        assert_eq!(*s.keyring.key.borrow(), None);
        // Nothing saved: still fine.
        assert!(s.remove().is_ok());
    }

    #[test]
    fn remove_deletes_the_file_even_if_the_keyring_fails() {
        let (_tmp, s) = store(Mode::Missing);
        s.save(KEY, true).unwrap();
        s.keyring.mode.set(Mode::Locked);
        assert!(s.remove().is_err());
        assert!(!s.file.exists());
    }

    /// Writes `contents` to the store's file with `mode`, bypassing `write_key_file`.
    fn plant(s: &Store<FakeKeyring>, contents: &[u8], mode: u32) {
        fs::create_dir_all(s.file.parent().unwrap()).unwrap();
        fs::write(&s.file, contents).unwrap();
        fs::set_permissions(&s.file, Permissions::from_mode(mode)).unwrap();
    }

    #[test]
    fn key_file_must_be_private() {
        let (_tmp, s) = store(Mode::Missing);
        plant(&s, KEY.as_bytes(), 0o644);
        let err = read_key_file(&s.file).unwrap_err();
        assert!(err.contains("chmod 600"), "{err}");
        assert!(load_with(&s).is_err());

        fs::set_permissions(&s.file, Permissions::from_mode(0o600)).unwrap();
        // Hand-written, without a trailing newline.
        assert_eq!(read_key_file(&s.file).unwrap().as_deref(), Some(KEY));
    }

    /// What [`load`] does, on a test store.
    fn load_with(s: &Store<FakeKeyring>) -> Result<Option<String>, String> {
        Ok(s.find().map_err(String::from)?.key)
    }

    #[test]
    fn bad_file_without_keyring_still_reports_no_keyring() {
        let (_tmp, s) = store(Mode::Missing);
        plant(&s, KEY.as_bytes(), 0o644);
        let st = s.status().unwrap();
        assert!(!st.saved && !st.keyring_available);
        assert_eq!(st.file_path.as_deref(), Some(s.file.to_str().unwrap()));
        assert!(st.problem.as_deref().unwrap().contains("chmod 600"));

        // Saving with consent replaces the bad file with a private one.
        s.save("sk_live_replacedreplaced", true).unwrap();
        assert_eq!(mode_of(&s.file), 0o600);
        let st = s.status().unwrap();
        assert_eq!(st.problem, None);
        assert_eq!(st.stored_in, Some(Backend::File));
    }

    #[test]
    fn bad_file_with_keyring_shows_the_keyring_key_and_the_problem() {
        let (_tmp, s) = store(Mode::Works);
        *s.keyring.key.borrow_mut() = Some(KEY.into());
        plant(&s, b"not a key", 0o600);
        let st = s.status().unwrap();
        assert!(st.saved && st.keyring_available);
        assert_eq!(st.stored_in, Some(Backend::Keyring));
        assert_eq!(st.file_path.as_deref(), Some(s.file.to_str().unwrap()));
        assert!(st.problem.is_some());
        // The sync code doesn't guess which key is current.
        assert!(load_with(&s).is_err());
        // Nothing was migrated or overwritten.
        assert_eq!(s.keyring.key.borrow().as_deref(), Some(KEY));
        assert!(s.file.exists());

        // Removing clears both.
        s.remove().unwrap();
        assert!(!s.file.exists());
        assert_eq!(s.status().unwrap().problem, None);
    }

    #[test]
    fn key_file_rejects_symlinks_and_odd_files() {
        let (tmp, s) = store(Mode::Missing);
        let real = tmp.path().join("elsewhere");
        fs::write(&real, KEY).unwrap();
        fs::set_permissions(&real, Permissions::from_mode(0o600)).unwrap();
        fs::create_dir_all(s.file.parent().unwrap()).unwrap();
        std::os::unix::fs::symlink(&real, &s.file).unwrap();
        let err = read_key_file(&s.file).unwrap_err();
        assert!(err.contains("symbolic link"), "{err}");

        fs::remove_file(&s.file).unwrap();
        fs::create_dir(&s.file).unwrap();
        assert!(read_key_file(&s.file).is_err());
    }

    #[test]
    fn key_file_rejects_bad_contents() {
        let (_tmp, s) = store(Mode::Missing);
        for bad in [
            b"".as_slice(),
            b"\n",
            b"abc def\n",
            b"\xff\xfe",
            "x".repeat(MAX_LEN + 1).as_bytes(),
            format!("{}\n\n", "x".repeat(MAX_LEN)).as_bytes(),
        ] {
            plant(&s, bad, 0o600);
            assert!(read_key_file(&s.file).is_err(), "{:?}", String::from_utf8_lossy(bad));
        }
        // The longest allowed key, with its newline.
        let longest = "x".repeat(MAX_LEN);
        plant(&s, format!("{longest}\n").as_bytes(), 0o600);
        assert_eq!(read_key_file(&s.file).unwrap(), Some(longest));
    }

    #[test]
    fn missing_key_file_is_none() {
        let (_tmp, s) = store(Mode::Missing);
        assert_eq!(read_key_file(&s.file).unwrap(), None);
        assert!(delete_key_file(&s.file).is_ok());
    }

    /// Talks to the real Secret Service, so it only runs on request:
    /// `cargo test -p cliplet -- --ignored`. Uses its own entry, not the real key's.
    #[test]
    #[ignore]
    fn keyring_round_trip() {
        let e = Entry::new(SERVICE, "selftest").unwrap();
        e.set_password("test-value-123").unwrap();
        assert_eq!(e.get_password().unwrap(), "test-value-123");
        e.delete_credential().unwrap();
        assert!(matches!(e.get_password(), Err(Error::NoEntry)));
    }

    /// The real backend with no session bus is classified as "no provider", which proves the
    /// downcast in [`classify`] matches the error type `keyring` actually wraps. Opt-in like the
    /// test above, and run alone because it changes the environment:
    /// `cargo test -p cliplet -- --ignored no_session_bus`.
    #[test]
    #[ignore]
    fn no_session_bus_is_unavailable() {
        // SAFETY: only this test reads or writes the environment while it runs (it is run alone).
        unsafe { std::env::set_var("DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent/bus") };
        let got = SystemKeyring.get();
        assert!(matches!(got, Err(KrError::Unavailable(_))), "{got:?}");
    }
}
