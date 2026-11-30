import { useEffect, useState } from "react";
import { api } from "../api";
import { Icon } from "../icons";

/**
 * Cloud API key: paste and save it, replace it or remove it. The key is stored in the system
 * keyring by the Rust side and never comes back to this page; only whether one is saved and
 * its last characters do. The typed value is cleared as soon as it is saved.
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
      },
      (e) => {
        setError(String(e));
        setStatus({ saved: false, ends_with: null });
        setEditing(true);
      },
    );
  }, []);

  const save = async (e) => {
    e.preventDefault();
    setBusy(true);
    setError("");
    try {
      const s = await api.setCloudKey(value);
      setStatus(s);
      setValue("");
      setVisible(false);
      setEditing(false);
      notify("API key saved to the system keyring");
    } catch (err) {
      setError(String(err));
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
      setError(String(err));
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
    return <p className="hint">Checking the system keyring...</p>;
  }

  return (
    <div className="cloud-key">
      {editing ? (
        <form className="key-form" onSubmit={save}>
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
              <Icon name="check" size={16} />
              Save key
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
            <span className="muted">
              {status.ends_with ? `Ending in ${status.ends_with}` : "Stored in the system keyring"}
            </span>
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
