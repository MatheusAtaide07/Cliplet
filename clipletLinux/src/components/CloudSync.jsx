import { useCallback, useEffect, useRef, useState } from "react";
import { api } from "../api";
import { relativeTime } from "../format";
import { Icon } from "../icons";

const message = (err) => err?.message ?? String(err);

/**
 * Step 1 of connecting: the SQL that creates Cliplet's tables and bucket in the user's Supabase
 * project. Shown on demand, with a copy button.
 */
export function SetupSql() {
  const [sql, setSql] = useState(null);
  const [open, setOpen] = useState(false);
  const [copied, setCopied] = useState(false);
  const area = useRef(null);

  const toggle = async () => {
    if (!sql) setSql(await api.cloudSetupSql());
    setOpen((o) => !o);
  };

  const copy = async () => {
    try {
      await navigator.clipboard.writeText(sql);
    } catch {
      // No async clipboard in this webview: copy the selection the old way.
      area.current?.select();
      document.execCommand("copy");
    }
    setCopied(true);
    setTimeout(() => setCopied(false), 2000);
  };

  return (
    <div className="setup-sql">
      <ol className="steps">
        <li>
          Create a project at supabase.com (or use one you have), open its <b>SQL Editor</b> and
          run Cliplet's setup SQL.{" "}
          <button type="button" className="link-btn" onClick={toggle} aria-expanded={open}>
            {open ? "Hide setup SQL" : "Show setup SQL"}
          </button>
        </li>
        <li>
          In <b>Project Settings → API Keys</b>, copy the project URL and a <b>secret key</b>{" "}
          (sb_secret_...) and save them below. The publishable key can't reach Cliplet's tables.
        </li>
      </ol>
      {open && sql && (
        <div className="sql-box">
          <textarea ref={area} className="sql-text" readOnly value={sql} spellCheck={false} />
          <button type="button" className="btn btn-small btn-ghost sql-copy" onClick={copy}>
            <Icon name={copied ? "check" : "copy"} size={14} />
            {copied ? "Copied" : "Copy SQL"}
          </button>
        </div>
      )}
    </div>
  );
}

/** The Supabase project URL: saved in Cliplet's settings (it isn't a secret). */
export function CloudUrlField({ notify }) {
  const [saved, setSaved] = useState(undefined); // undefined while loading, null when none
  const [value, setValue] = useState("");
  const [editing, setEditing] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");

  useEffect(() => {
    api.getCloudUrl().then(
      (url) => {
        setSaved(url);
        setEditing(!url);
      },
      (e) => {
        setError(message(e));
        setSaved(null);
        setEditing(true);
      },
    );
  }, []);

  const save = async (e) => {
    e.preventDefault();
    setBusy(true);
    setError("");
    try {
      const url = await api.setCloudUrl(value);
      setSaved(url || null);
      setValue("");
      setEditing(!url);
      notify(url ? "Project URL saved" : "Project URL removed");
    } catch (err) {
      setError(message(err));
    } finally {
      setBusy(false);
    }
  };

  if (saved === undefined) return null;

  return (
    <div className="cloud-key">
      {editing ? (
        <form className="key-form" onSubmit={save}>
          <label className="field-label" htmlFor="cloud-url">
            Project URL
          </label>
          <div className="key-row">
            <div className="key-input">
              <Icon name="link" size={16} className="key-icon" />
              <input
                id="cloud-url"
                className="input url-input"
                value={value}
                onChange={(e) => {
                  setValue(e.target.value);
                  setError("");
                }}
                placeholder="https://abcd1234.supabase.co"
                autoComplete="off"
                autoCorrect="off"
                autoCapitalize="off"
                spellCheck={false}
              />
            </div>
            <button className="btn btn-violet" type="submit" disabled={busy || !value.trim()}>
              <Icon name="check" size={16} />
              Save URL
            </button>
          </div>
          {saved && (
            <button type="button" className="link-btn" onClick={() => setEditing(false)}>
              Keep {saved}
            </button>
          )}
        </form>
      ) : (
        <div className="key-saved">
          <span className="key-badge">
            <Icon name="check" size={14} />
          </span>
          <div className="key-saved-text">
            <span className="strong">Project URL</span>
            <span className="muted url-saved">{saved}</span>
          </div>
          <button
            className="btn btn-small btn-ghost"
            onClick={() => {
              setValue(saved);
              setEditing(true);
            }}
          >
            Change
          </button>
        </div>
      )}
      {error && <p className="form-error">{error}</p>}
    </div>
  );
}

const STATE_LABEL = {
  not_configured: "Not connected",
  syncing: "Syncing...",
  idle: "Up to date",
  offline: "Can't reach Supabase, retrying",
  error: "Sync stopped",
};

/** Where the sync is: refreshed every 2 s while Settings is open, with a Sync now button.
 * `onConnected` is told whether a project and key are saved. */
export function SyncStatus({ onConnected }) {
  const [status, setStatus] = useState(null);
  const [now, setNow] = useState(Date.now());
  const [asked, setAsked] = useState(false);

  const load = useCallback(() => {
    api.syncStatus().then(
      (s) => {
        setStatus(s);
        setNow(Date.now());
        onConnected(s.state !== "not_configured");
      },
      (e) => setStatus({ state: "error", message: message(e) }),
    );
  }, [onConnected]);

  useEffect(() => {
    load();
    const t = setInterval(load, 2000);
    return () => clearInterval(t);
  }, [load]);

  if (!status) return null;

  const syncNow = () => {
    api.syncNow().then(load, () => {});
    setAsked(true);
    setTimeout(() => setAsked(false), 1500);
  };

  const { state } = status;
  let label = STATE_LABEL[state] ?? state;
  if (state === "idle" && status.last_sync_at) {
    label = `Up to date · checked ${relativeTime(status.last_sync_at, now).toLowerCase()}`;
  }
  const waiting = [
    status.pending_uploads > 0 && `${status.pending_uploads} waiting to upload`,
    status.pending_downloads > 0 && `${status.pending_downloads} downloading`,
    status.failed > 0 && `${status.failed} failed`,
  ].filter(Boolean);

  return (
    <div className={`sync-status sync-${state}`} role="status">
      <span className="sync-dot" aria-hidden="true" />
      <div className="sync-text">
        <span className="strong">{label}</span>
        {waiting.length > 0 && <span className="muted">{waiting.join(" · ")}</span>}
        {status.message && state !== "idle" && state !== "syncing" && (
          <span className="sync-message">{status.message}</span>
        )}
        {status.message && state === "idle" && <span className="muted">{status.message}</span>}
      </div>
      {state !== "not_configured" && (
        <button
          className="btn btn-small btn-ghost"
          onClick={syncNow}
          disabled={state === "syncing" || asked}
          title="Sync now and retry failed entries"
        >
          <Icon name="refresh" size={14} />
          Sync now
        </button>
      )}
    </div>
  );
}
