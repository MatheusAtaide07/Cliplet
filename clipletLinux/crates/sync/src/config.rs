//! Where the cloud is: the Supabase project URL, kept in the local `settings` table (it isn't a
//! secret), and the API key, which the app reads from the system keyring and passes in.

use cliplet_core::db::{self, Connection};

pub const URL_SETTING: &str = "cloud_project_url";

/// Everything needed to reach the project.
#[derive(Clone, PartialEq, Eq)]
pub struct CloudConfig {
    /// Normalized by [`normalize_url`].
    pub url: String,
    pub key: String,
}

// Never print the key.
impl std::fmt::Debug for CloudConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("CloudConfig").field("url", &self.url).finish_non_exhaustive()
    }
}

/// Checks a project URL and returns it as `scheme://host[:port]`, with no path or trailing
/// slash. Plain `http` is only accepted for this machine (a local `supabase start`); anything
/// else must be `https`, since the key travels in every request.
pub fn normalize_url(input: &str) -> Result<String, String> {
    let input = input.trim();
    if input.is_empty() {
        return Err("Paste your Supabase project URL first.".into());
    }
    let with_scheme =
        if input.contains("://") { input.to_string() } else { format!("https://{input}") };
    let url = url::Url::parse(&with_scheme)
        .map_err(|e| format!("That doesn't look like a URL ({e}). It should look like https://abcd1234.supabase.co"))?;
    let host = url.host_str().unwrap_or_default();
    if host.is_empty() {
        return Err("The URL needs a host, like https://abcd1234.supabase.co".into());
    }
    let local = matches!(host, "localhost" | "127.0.0.1" | "[::1]" | "::1");
    match url.scheme() {
        "https" => {}
        "http" if local => {}
        "http" => return Err("Use https:// for the project URL: the API key is sent with every request.".into()),
        s => return Err(format!("Project URLs start with https://, not {s}://")),
    }
    if !url.username().is_empty() || url.password().is_some() {
        return Err("Leave the user name and password out of the URL.".into());
    }
    if url.query().is_some() || url.fragment().is_some() {
        return Err("Use the project URL alone, without ? or #.".into());
    }
    if !matches!(url.path(), "" | "/") {
        return Err(
            "Use the project URL alone (like https://abcd1234.supabase.co), without /rest/v1 or another path."
                .into(),
        );
    }
    let port = url.port().map(|p| format!(":{p}")).unwrap_or_default();
    Ok(format!("{}://{host}{port}", url.scheme()))
}

/// The saved project URL; `None` when there is none.
pub fn project_url(conn: &Connection) -> db::Result<Option<String>> {
    Ok(db::setting_str(conn, URL_SETTING)?.filter(|u| !u.trim().is_empty()))
}

/// Checks, normalizes and saves the project URL (an empty one clears it). Returns what was saved.
pub fn set_project_url(conn: &Connection, input: &str) -> Result<String, String> {
    let url = if input.trim().is_empty() { String::new() } else { normalize_url(input)? };
    db::set_setting(conn, URL_SETTING, &url).map_err(|e| e.to_string())?;
    Ok(url)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_project_urls() {
        let ok = |s: &str| normalize_url(s).unwrap();
        assert_eq!(ok("https://abcd.supabase.co"), "https://abcd.supabase.co");
        assert_eq!(ok("  https://abcd.supabase.co/  "), "https://abcd.supabase.co");
        assert_eq!(ok("abcd.supabase.co"), "https://abcd.supabase.co");
        assert_eq!(ok("http://localhost:54321"), "http://localhost:54321");
        assert_eq!(ok("http://127.0.0.1:54321/"), "http://127.0.0.1:54321");
        assert_eq!(ok("HTTPS://ABCD.supabase.co"), "https://abcd.supabase.co");
        for bad in [
            "",
            "   ",
            "http://abcd.supabase.co",
            "ftp://abcd.supabase.co",
            "https://abcd.supabase.co/rest/v1",
            "https://abcd.supabase.co?x=1",
            "https://user:pw@abcd.supabase.co",
            "https://",
        ] {
            assert!(normalize_url(bad).is_err(), "{bad:?}");
        }
    }

    #[test]
    fn saves_the_url_in_settings() {
        let conn = db::open_in_memory().unwrap();
        assert_eq!(project_url(&conn).unwrap(), None);
        assert_eq!(set_project_url(&conn, "abcd.supabase.co/").unwrap(), "https://abcd.supabase.co");
        assert_eq!(project_url(&conn).unwrap().as_deref(), Some("https://abcd.supabase.co"));
        assert!(set_project_url(&conn, "http://abcd.supabase.co").is_err());
        assert_eq!(project_url(&conn).unwrap().as_deref(), Some("https://abcd.supabase.co"));
        set_project_url(&conn, "").unwrap();
        assert_eq!(project_url(&conn).unwrap(), None);
    }

    #[test]
    fn debug_hides_the_key() {
        let c = CloudConfig { url: "https://a.supabase.co".into(), key: "sb_secret_xyz".into() };
        assert!(!format!("{c:?}").contains("sb_secret"));
    }
}
