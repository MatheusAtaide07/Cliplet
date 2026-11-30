//! The user's API key for the cloud database.
//!
//! It is a credential, so it is kept in the desktop's secret store (Secret Service: KWallet on
//! KDE, GNOME Keyring elsewhere), never in the SQLite file. The UI can save or remove it but
//! never reads it back: it only learns whether a key is saved and its last characters. The sync
//! code will read it here with [`load`].

use keyring::{Entry, Error};
use serde::Serialize;

const SERVICE: &str = "cliplet";
const ACCOUNT: &str = "cloud-api-key";
const MAX_LEN: usize = 4096;

/// What the Settings dialog shows about the saved key.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct KeyStatus {
    pub saved: bool,
    /// Last 4 characters, only for keys long enough that this gives nothing useful away.
    pub ends_with: Option<String>,
}

fn entry() -> Result<Entry, String> {
    Entry::new(SERVICE, ACCOUNT).map_err(describe)
}

fn describe(e: Error) -> String {
    match e {
        Error::NoStorageAccess(_) | Error::PlatformFailure(_) => format!(
            "The system keyring is not available ({e}). Cliplet needs a Secret Service \
             provider such as KWallet or GNOME Keyring to store the key."
        ),
        e => e.to_string(),
    }
}

fn status_of(key: Option<&str>) -> KeyStatus {
    match key {
        None => KeyStatus { saved: false, ends_with: None },
        Some(k) => {
            let chars: Vec<char> = k.chars().collect();
            let ends_with = (chars.len() >= 16).then(|| chars[chars.len() - 4..].iter().collect());
            KeyStatus { saved: true, ends_with }
        }
    }
}

/// The saved key, if any. For the sync code; not exposed to the UI.
pub fn load() -> Result<Option<String>, String> {
    match entry()?.get_password() {
        Ok(k) => Ok(Some(k)),
        Err(Error::NoEntry) => Ok(None),
        Err(e) => Err(describe(e)),
    }
}

pub fn status() -> Result<KeyStatus, String> {
    Ok(status_of(load()?.as_deref()))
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

pub fn save(key: &str) -> Result<KeyStatus, String> {
    let key = clean(key)?;
    entry()?.set_password(&key).map_err(describe)?;
    Ok(status_of(Some(&key)))
}

pub fn remove() -> Result<KeyStatus, String> {
    match entry()?.delete_credential() {
        Ok(()) | Err(Error::NoEntry) => Ok(status_of(None)),
        Err(e) => Err(describe(e)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clean_rejects_bad_input() {
        assert_eq!(clean("  abc123  ").unwrap(), "abc123");
        assert!(clean("   ").is_err());
        assert!(clean("abc 123").is_err());
        assert!(clean("abc\n123").is_err());
        assert!(clean(&"x".repeat(MAX_LEN + 1)).is_err());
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

    #[test]
    fn status_hides_short_keys() {
        assert_eq!(status_of(None), KeyStatus { saved: false, ends_with: None });
        assert_eq!(status_of(Some("short")).ends_with, None);
        assert_eq!(
            status_of(Some("sk_live_0123456789abWXYZ")).ends_with.as_deref(),
            Some("WXYZ")
        );
    }
}
