import { useEffect, useState } from "react";
import { api } from "../api";
import { hotkeyFromEvent, hotkeyLabel } from "../hotkey";

/** The global shortcut that opens and closes the panel: click, then press the keys. */
export default function HotkeySetting({ notify }) {
  const [state, setState] = useState(null); // { supported, key }, null until loaded
  const [recording, setRecording] = useState(false);
  const [error, setError] = useState("");

  useEffect(() => {
    api.getHotkey().then(setState, (e) => notify(String(e), "error"));
  }, [notify]);

  const save = async (key) => {
    setRecording(false);
    try {
      setState({ supported: true, key: await api.setHotkey(key) });
      setError("");
    } catch (e) {
      setError(String(e));
    }
  };

  const onKeyDown = (e) => {
    if (!recording) return;
    e.preventDefault();
    e.stopPropagation();
    if (e.key === "Escape") {
      setRecording(false);
      return;
    }
    const { key, problem } = hotkeyFromEvent(e);
    if (key) save(key);
    else setError(problem ?? "");
  };

  if (state && !state.supported) {
    return (
      <section className="setting">
        <h3>Global shortcut</h3>
        <p className="hint">
          Cliplet can only set it on KDE Plasma. On this desktop, bind a key to the command{" "}
          <code>cliplet</code> in the system or compositor settings.
        </p>
      </section>
    );
  }

  const key = state?.key;
  return (
    <section className="setting">
      <h3>Global shortcut</h3>
      <div className="hotkey-row">
        <button
          className={`hotkey${key || recording ? "" : " empty"}`}
          data-recording={recording || undefined}
          disabled={!state}
          onClick={() => {
            setError("");
            setRecording(true);
          }}
          onKeyDown={onKeyDown}
          // Space on a button clicks it on key up, which would start recording again.
          onKeyUp={(e) => e.preventDefault()}
          onBlur={() => setRecording(false)}
        >
          {recording ? "Press the keys..." : key ? hotkeyLabel(key) : "Click to set"}
        </button>
        {key && (
          <button className="btn btn-ghost hotkey-clear" onClick={() => save(null)}>
            Remove
          </button>
        )}
      </div>
      {error && (
        <p className="form-error" role="alert">
          {error}
        </p>
      )}
      <p className="hint">Opens and closes the panel from any app while Cliplet is running.</p>
    </section>
  );
}
