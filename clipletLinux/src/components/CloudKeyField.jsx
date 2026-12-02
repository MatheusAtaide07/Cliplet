import { useEffect, useState } from "react";
import { api } from "../api";
import { Icon } from "../icons";

// Used when the keyring itself failed (locked, dismissed): it exists, so keyring_available.
const EMPTY = {
  saved: false,
  ends_with: null,
  stored_in: null,
  file_path: null,
  keyring_available: true,
  problem: null,
};

/** Commands fail with a string, except set_cloud_key, which fails with { code, message }. */
const message = (err) => err?.message ?? String(err);

/**
 * Cloud API key: paste and save it, replace it or remove it. The key is stored by the Rust side,
 * in the system keyring or, when there is none and the user agrees, in a file only they can
 * read; it never comes back to this page. Only whether one is saved, where, and its last
 * characters do. The typed value is cleared as soon as it is saved.
 */
export default function CloudKeyField({ notify }) {
  const [status, setStatus] = useState(null); // null while loading
  const [editing, setEditing] = useState(false);
  const [value, setValue] = useState("");
  const [visible, setVisible] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [confirmRemove, setConfirmRemove] = useState(false);

  useEffect(() => {
    api.cloudKeyStatus().then(
      (s) => {
        setStatus(s);
        setEditing(!s.saved);
        // An unusable key file. The rest of the status is still right, so the form offers the
        // keyring or the private file as usual; saving replaces the file, removing deletes it.
        if (s.problem) setError(s.problem);
      },
      (e) => {
        setError(message(e));
        setStatus(EMPTY);
        setEditing(true);
      },
    );
  }, []);

  // No keyring: saving writes the private file, and pressing that button is the consent.
  const toFile = status?.keyring_available === false;

  const save = async (e) => {
    e.preventDefault();
    setBusy(true);
    setError("");
    try {
      const s = await api.setCloudKey(value, toFile);
      setStatus(s);
      setValue("");
      setVisible(false);
      setEditing(false);
      notify(
        s.stored_in === "file"
          ? "API key saved to a private file"
          : "API key saved to the system keyring",
      );
    } catch (err) {
      if (err?.code === "keyring_unavailable") {
        // The keyring went away after the status check: nothing was written. Show the file
        // notice (the fresh status also has its path) so the user can choose it.
        setStatus((s) => ({ ...s, keyring_available: false }));
        api.cloudKeyStatus().then(setStatus, () => {});
      } else {
        setError(message(err));
      }
    } finally {
      setBusy(false);
    }
  };

  const remove = async () => {
    if (!confirmRemove) {
      setConfirmRemove(true);
      return;
    }
    setBusy(true);
    setError("");
    try {
      const s = await api.removeCloudKey();
      setStatus(s);
      setEditing(true);
      setConfirmRemove(false);
      notify("API key removed");
    } catch (err) {
      setError(message(err));
    } finally {
      setBusy(false);
    }
  };

  const cancelEdit = () => {
    setValue("");
    setVisible(false);
    setError("");
    setEditing(false);
  };

  if (status === null) {
    return <p className="hint">Checking where the key is saved...</p>;
  }

  const where = status.stored_in === "file" ? "private file" : "system keyring";

  return (
    <div className="cloud-key">
      {editing ? (
        <form className="key-form" onSubmit={save}>
          {toFile && (
            <div className="key-notice" role="note">
              <Icon name="alert" size={16} />
              <div>
                <p>
                  <span className="strong">No system keyring found.</span> The key will be saved in
                  a file only you can read. It is not encrypted, so anyone with access to your
                  disk or its backups could read it. Install KWallet or GNOME Keyring to keep it
                  in a keyring instead.
                </p>
                {status.file_path && <code>{status.file_path}</code>}
              </div>
            </div>
          )}
          <label className="field-label" htmlFor="cloud-key">
            API key
          </label>
          <div className="key-row">
            <div className="key-input">
              <Icon name="key" size={16} className="key-icon" />
              <input
                id="cloud-key"
                className="input"
                type={visible ? "text" : "password"}
                value={value}
                onChange={(e) => {
                  setValue(e.target.value);
                  setError("");
                }}
                placeholder="Paste your cloud API key"
                autoComplete="off"
                autoCorrect="off"
                autoCapitalize="off"
                spellCheck={false}
              />
              <button
                type="button"
                className="icon-btn key-reveal"
                onClick={() => setVisible((v) => !v)}
                title={visible ? "Hide key" : "Show key"}
                aria-label={visible ? "Hide key" : "Show key"}
              >
                <Icon name={visible ? "eyeOff" : "eye"} size={16} />
              </button>
            </div>
            <button className="btn btn-violet" type="submit" disabled={busy || !value.trim()}>
              <Icon name={toFile ? "file" : "check"} size={16} />
              {toFile ? "Save to private file" : "Save key"}
            </button>
          </div>
          {status.saved && (
            <button type="button" className="link-btn" onClick={cancelEdit}>
              Keep the saved key
            </button>
          )}
        </form>
      ) : (
        <div className="key-saved">
          <span className="key-badge">
            <Icon name="check" size={14} />
          </span>
          <div className="key-saved-text">
            <span className="strong">API key saved</span>
            <span className="muted" title={status.file_path ?? undefined}>
              {status.ends_with ? `Ending in ${status.ends_with} · ${where}` : `In the ${where}`}
            </span>
            {status.stored_in === "file" && status.file_path && (
              <code className="key-file">{status.file_path}</code>
            )}
          </div>
          <button className="btn btn-small btn-ghost" onClick={() => setEditing(true)} disabled={busy}>
            Replace
          </button>
          <button className="btn btn-small btn-red" onClick={remove} disabled={busy}>
            <Icon name="trash" size={14} />
            {confirmRemove ? "Confirm" : "Remove"}
          </button>
        </div>
      )}
      {error && <p className="form-error">{error}</p>}
    </div>
  );
}
