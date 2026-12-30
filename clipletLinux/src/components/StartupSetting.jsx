import { useEffect, useState } from "react";
import { api } from "../api";

/** Whether Cliplet starts, hidden, when the user logs in. */
export default function StartupSetting({ notify }) {
  const [state, setState] = useState(null); // { available, enabled }, null until loaded

  useEffect(() => {
    api.getAutostart().then(setState, (e) => notify(String(e), "error"));
  }, [notify]);

  const toggle = async () => {
    const enabled = !state.enabled;
    try {
      await api.setAutostart(enabled);
      setState({ ...state, enabled });
    } catch (e) {
      notify(String(e), "error");
    }
  };

  const on = Boolean(state?.enabled);
  return (
    <section className="setting">
      <div className="setting-row">
        <h3 id="startup-label">Open at startup</h3>
        <button
          className={`switch${on ? " on" : ""}`}
          role="switch"
          aria-checked={on}
          aria-labelledby="startup-label"
          // An entry left by the built app can still be turned off from a dev build.
          disabled={!state || (!state.available && !on)}
          onClick={toggle}
        />
      </div>
      <p className="hint">
        {state && !state.available
          ? "Only the built app can open at startup. This is a development build."
          : "Starts hidden when you log in, ready for the shortcut and syncing."}
      </p>
    </section>
  );
}
