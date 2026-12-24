//! [`Remote`] over Supabase's HTTP APIs: PostgREST (`/rest/v1`) for the tables setup.sql
//! creates, and Storage (`/storage/v1`) for file content.
//!
//! Authentication: the key goes in the `apikey` header. Legacy JWT keys (service_role,
//! `eyJ...`) also go in `Authorization: Bearer`; the newer `sb_secret_...` keys must not, the
//! gateway turns `apikey` into a token itself.

use std::{
    fs::File,
    io::{self, Write},
    path::Path,
    time::Duration,
};

use serde::{Serialize, de::DeserializeOwned};
use ureq::{Agent, RequestBuilder, http::Response, typestate::WithBody, typestate::WithoutBody};

use crate::{
    config::CloudConfig,
    remote::{EntryPatch, Remote, RemoteBoard, RemoteDevice, RemoteEntry, RemoteError, RemoteResult},
};

pub const BUCKET: &str = "cliplet-media";
const DEVICES: &str = "cliplet_devices";
const BOARDS: &str = "cliplet_boards";
const ENTRIES: &str = "cliplet_entries";
/// A page of entries can hold up to `limit` rows of inline text (64 KB each by default).
const JSON_LIMIT: u64 = 64 * 1024 * 1024;

pub struct Supabase {
    agent: Agent,
    /// `https://<project>.supabase.co`, no trailing slash.
    base: String,
    key: String,
    bearer: bool,
}

impl Supabase {
    pub fn new(config: &CloudConfig) -> Self {
        let agent: Agent = Agent::config_builder()
            // Statuses are sorted in `check`, with the server's message.
            .http_status_as_error(false)
            .user_agent(concat!("cliplet-sync/", env!("CARGO_PKG_VERSION")))
            .timeout_connect(Some(Duration::from_secs(15)))
            .timeout_recv_response(Some(Duration::from_secs(60)))
            // Files can be large; these only stop a transfer that stalls for this long.
            .timeout_per_read(Some(Duration::from_secs(60)))
            .timeout_per_write(Some(Duration::from_secs(60)))
            .build()
            .into();
        Supabase {
            agent,
            base: config.url.clone(),
            key: config.key.clone(),
            bearer: config.key.starts_with("eyJ"),
        }
    }

    fn auth<B>(&self, req: RequestBuilder<B>) -> RequestBuilder<B> {
        let req = req.header("apikey", &self.key);
        if self.bearer { req.header("Authorization", format!("Bearer {}", self.key)) } else { req }
    }

    fn rest_url(&self, table: &str) -> String {
        format!("{}/rest/v1/{table}", self.base)
    }

    fn object_url(&self, name: &str) -> String {
        format!("{}/storage/v1/object/{BUCKET}/{name}", self.base)
    }

    fn get(&self, url: &str) -> RequestBuilder<WithoutBody> {
        self.auth(self.agent.get(url))
    }

    fn post(&self, url: &str) -> RequestBuilder<WithBody> {
        self.auth(self.agent.post(url))
    }

    /// `server_seq > after`, oldest first.
    fn since<T: DeserializeOwned>(&self, table: &str, after: i64, limit: usize) -> RemoteResult<Vec<T>> {
        let resp = self
            .get(&self.rest_url(table))
            .query("select", "*")
            .query("server_seq", format!("gt.{after}"))
            .query("order", "server_seq.asc")
            .query("limit", limit.to_string())
            .call();
        read_json(check(resp, What::Rest)?)
    }

    /// Insert or update by id; returns the stored row.
    fn upsert<T: Serialize, R: DeserializeOwned>(&self, table: &str, row: &T) -> RemoteResult<R> {
        let resp = self
            .post(&self.rest_url(table))
            .query("on_conflict", "id")
            .header("Prefer", "resolution=merge-duplicates,return=representation")
            .send_json(row);
        let mut rows: Vec<R> = read_json(check(resp, What::Rest)?)?;
        rows.pop()
            .ok_or_else(|| RemoteError::Rejected(format!("{table}: the server returned no row")))
    }

    /// Update the row with this id; `None` when there is none.
    fn patch<T: Serialize, R: DeserializeOwned>(&self, table: &str, id: &str, body: &T) -> RemoteResult<Option<R>> {
        let resp = self
            .auth(self.agent.patch(&self.rest_url(table)))
            .query("id", format!("eq.{id}"))
            .header("Prefer", "return=representation")
            .send_json(body);
        let mut rows: Vec<R> = read_json(check(resp, What::Rest)?)?;
        Ok(rows.pop())
    }
}

impl Remote for Supabase {
    fn check_setup(&self) -> RemoteResult<()> {
        for table in [DEVICES, BOARDS, ENTRIES] {
            let resp = self.get(&self.rest_url(table)).query("select", "id").query("limit", "1").call();
            check(resp, What::Rest)?;
        }
        let resp = self.get(&format!("{}/storage/v1/bucket/{BUCKET}", self.base)).call();
        check(resp, What::Bucket)?;
        Ok(())
    }

    fn upsert_device(&self, device: &RemoteDevice) -> RemoteResult<RemoteDevice> {
        self.upsert(DEVICES, device)
    }

    fn get_device(&self, id: &str) -> RemoteResult<Option<RemoteDevice>> {
        let resp = self
            .get(&self.rest_url(DEVICES))
            .query("select", "*")
            .query("id", format!("eq.{id}"))
            .call();
        let mut rows: Vec<RemoteDevice> = read_json(check(resp, What::Rest)?)?;
        Ok(rows.pop())
    }

    fn upsert_board(&self, board: &RemoteBoard) -> RemoteResult<RemoteBoard> {
        self.upsert(BOARDS, board)
    }

    fn upsert_entry(&self, entry: &RemoteEntry) -> RemoteResult<RemoteEntry> {
        self.upsert(ENTRIES, entry)
    }

    fn patch_entry(&self, id: &str, patch: &EntryPatch) -> RemoteResult<Option<RemoteEntry>> {
        self.patch(ENTRIES, id, patch)
    }

    fn delete_entry(&self, id: &str, deleted_at: i64) -> RemoteResult<Option<RemoteEntry>> {
        self.patch(ENTRIES, id, &serde_json::json!({ "deleted_at": deleted_at }))
    }

    fn devices_since(&self, after: i64, limit: usize) -> RemoteResult<Vec<RemoteDevice>> {
        self.since(DEVICES, after, limit)
    }

    fn boards_since(&self, after: i64, limit: usize) -> RemoteResult<Vec<RemoteBoard>> {
        self.since(BOARDS, after, limit)
    }

    fn entries_since(&self, after: i64, limit: usize) -> RemoteResult<Vec<RemoteEntry>> {
        self.since(ENTRIES, after, limit)
    }

    fn put_object(&self, name: &str, file: &Path, mime_type: &str) -> RemoteResult<()> {
        let f = File::open(file)
            .map_err(|e| RemoteError::Rejected(format!("cannot read {}: {e}", file.display())))?;
        let resp = self
            .post(&self.object_url(name))
            .header("x-upsert", "true")
            .header("Content-Type", mime_type)
            .send(f);
        check(resp, What::Object).map(drop)
    }

    fn get_object(&self, name: &str, out: &mut dyn Write) -> RemoteResult<()> {
        let resp = check(self.get(&self.object_url(name)).call(), What::Object)?;
        let mut reader = resp.into_body().into_reader();
        io::copy(&mut reader, out)
            .map_err(|e| RemoteError::Network(format!("download of {name} failed: {e}")))?;
        Ok(())
    }

    fn delete_object(&self, name: &str) -> RemoteResult<()> {
        let resp = self.auth(self.agent.delete(&self.object_url(name))).call();
        match check(resp, What::Object) {
            Ok(_) => Ok(()),
            Err(RemoteError::Rejected(m)) if is_not_found(&m) => Ok(()),
            Err(e) => Err(e),
        }
    }
}

/// Which API answered, to word the errors.
#[derive(Clone, Copy)]
enum What {
    Rest,
    Bucket,
    Object,
}

const SETUP_HINT: &str =
    "Run Cliplet's setup SQL in your Supabase project (Settings → Cloud database → Show setup SQL).";

/// Turns a transport failure or an error status into a [`RemoteError`].
fn check(resp: Result<Response<ureq::Body>, ureq::Error>, what: What) -> RemoteResult<Response<ureq::Body>> {
    let mut resp = resp.map_err(|e| RemoteError::Network(format!("cannot reach Supabase: {e}")))?;
    let status = resp.status().as_u16();
    if (200..300).contains(&status) {
        return Ok(resp);
    }
    let body = resp
        .body_mut()
        .with_config()
        .limit(64 * 1024)
        .lossy_utf8(true)
        .read_to_string()
        .unwrap_or_default();
    Err(classify(status, &body, what))
}

/// Sorts an error response. PostgREST answers `{ code, message, details, hint }`; Storage
/// answers `{ statusCode, error, message }`, sometimes with HTTP 400 for a missing object.
fn classify(status: u16, body: &str, what: What) -> RemoteError {
    let json: serde_json::Value = serde_json::from_str(body).unwrap_or_default();
    let field = |k: &str| json.get(k).and_then(|v| v.as_str()).unwrap_or_default().to_string();
    let code = field("code");
    let message = match field("message") {
        m if !m.is_empty() => m,
        _ if !body.trim().is_empty() => body.trim().chars().take(300).collect(),
        _ => format!("HTTP {status}"),
    };
    let detail = format!("{message} (HTTP {status})");

    match (status, what) {
        (408 | 429 | 500..=599, _) => RemoteError::Network(format!("Supabase is not answering: {detail}")),
        // Tables missing from the schema cache, or a table/function that doesn't exist.
        (_, What::Rest) if matches!(code.as_str(), "PGRST205" | "PGRST202" | "42P01" | "42883") => {
            RemoteError::Setup(format!("The Cliplet tables are missing: {detail}. {SETUP_HINT}"))
        }
        // Permission denied: grants missing, or a key without the service role (anon key).
        (_, What::Rest) if code == "42501" || status == 403 => RemoteError::Auth(format!(
            "The API key can't use the Cliplet tables: {detail}. Use the project's secret key \
             (sb_secret_...), not the publishable (anon) key, and run the setup SQL again."
        )),
        (401, _) => RemoteError::Auth(format!(
            "Supabase refused the API key: {detail}. Use the project's secret key (sb_secret_...) \
             or its service_role key."
        )),
        (_, What::Bucket) if status == 403 => RemoteError::Auth(format!(
            "The API key can't use Storage: {detail}. Use the project's secret key."
        )),
        (_, What::Bucket) => RemoteError::Setup(format!(
            "The {BUCKET} storage bucket is missing: {detail}. {SETUP_HINT}"
        )),
        (_, What::Object) if field("error").to_ascii_lowercase().contains("bucket")
            || message.to_ascii_lowercase().contains("bucket not found") =>
        {
            RemoteError::Setup(format!("The {BUCKET} storage bucket is missing: {detail}. {SETUP_HINT}"))
        }
        (403, What::Object) => RemoteError::Auth(format!(
            "The API key can't use Storage: {detail}. Use the project's secret key."
        )),
        (413, _) => RemoteError::Rejected(format!(
            "Too large for your Supabase project's upload limit (Storage settings): {detail}"
        )),
        _ => RemoteError::Rejected(detail),
    }
}

fn is_not_found(message: &str) -> bool {
    let m = message.to_ascii_lowercase();
    m.contains("not found") || m.contains("not_found") || m.contains("http 404")
}

fn read_json<T: DeserializeOwned>(resp: Response<ureq::Body>) -> RemoteResult<T> {
    resp.into_body()
        .into_with_config()
        .limit(JSON_LIMIT)
        .read_json()
        .map_err(|e| RemoteError::Network(format!("unexpected answer from Supabase: {e}")))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn kind(e: &RemoteError) -> &'static str {
        match e {
            RemoteError::Network(_) => "network",
            RemoteError::Auth(_) => "auth",
            RemoteError::Setup(_) => "setup",
            RemoteError::Rejected(_) => "rejected",
        }
    }

    #[test]
    fn classifies_error_responses() {
        let missing = r#"{"code":"PGRST205","message":"Could not find the table 'public.cliplet_entries' in the schema cache"}"#;
        assert_eq!(kind(&classify(404, missing, What::Rest)), "setup");
        let denied = r#"{"code":"42501","message":"permission denied for table cliplet_entries"}"#;
        // The publishable (anon) key: PostgREST says 401 with 42501.
        let e = classify(401, denied, What::Rest);
        assert_eq!(kind(&e), "auth");
        assert!(e.message().contains("publishable"));
        assert_eq!(kind(&classify(403, denied, What::Rest)), "auth");
        assert_eq!(kind(&classify(401, r#"{"message":"Invalid API key"}"#, What::Rest)), "auth");
        assert_eq!(kind(&classify(503, "", What::Rest)), "network");
        assert_eq!(kind(&classify(429, "", What::Object)), "network");
        let bad = r#"{"code":"23514","message":"new row violates check constraint"}"#;
        assert_eq!(kind(&classify(400, bad, What::Rest)), "rejected");

        let no_bucket = r#"{"statusCode":"404","error":"Bucket not found","message":"Bucket not found"}"#;
        assert_eq!(kind(&classify(400, no_bucket, What::Bucket)), "setup");
        assert_eq!(kind(&classify(400, no_bucket, What::Object)), "setup");
        let no_object = r#"{"statusCode":"404","error":"not_found","message":"Object not found"}"#;
        let e = classify(400, no_object, What::Object);
        assert_eq!(kind(&e), "rejected");
        assert!(is_not_found(e.message()));
        assert_eq!(kind(&classify(413, r#"{"message":"Payload too large"}"#, What::Object)), "rejected");
        assert!(classify(500, "", What::Rest).message().contains("HTTP 500"));
    }
}
