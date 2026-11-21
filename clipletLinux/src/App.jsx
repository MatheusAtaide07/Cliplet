// Test screen: lists the clipboard entries saved in the local SQLite database, with a type filter.
//
// How this page gets to the database
// ----------------------------------
// This component runs in Tauri's webview, which has no file or SQLite access. It reads data by
// calling Rust commands with `invoke` (imported below):
//
//   invoke("list_entries", { kind })  →  Tauri IPC  →  `list_entries` in src-tauri/src/lib.rs
//                                     →  SQL query on ~/.local/share/cliplet/cliplet.db
//                                     ←  rows serialized to JSON, returned as JS objects
//
// `invoke` returns a Promise. It resolves with the command's return value, or rejects with the
// error string if the Rust side returned Err. Only commands registered in `generate_handler!`
// in lib.rs can be called this way.
//
// The capture daemon writes to the same file from another process. React isn't told about new
// rows, so the list is re-fetched every 2 seconds.
//
// "Delete after" sets settings.retention_days: entries not used for that many days are deleted
// with their media file (by the daemon's hourly timer, and right away when the value changes).
// Entries in a board are kept.

import { useCallback, useEffect, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import "./App.css";

// The six values allowed in entries.kind (see crates/core/schema.sql).
const KINDS = ["text", "image", "color", "file", "link", "unknown"];
const REFRESH_MS = 2000;
// Values accepted by `set_retention_days` (crates/core/src/retention.rs). 0 = never.
const RETENTION_OPTIONS = [
  { days: 7, label: "7 days" },
  { days: 15, label: "15 days" },
  { days: 30, label: "30 days" },
  { days: 0, label: "never" },
];

function App() {
  const [dbPath, setDbPath] = useState("");
  const [kind, setKind] = useState(""); // "" = all types
  const [entries, setEntries] = useState([]);
  const [error, setError] = useState("");
  const [retentionDays, setRetentionDays] = useState(null); // null until loaded

  const load = useCallback(async () => {
    try {
      // `kind` goes to the Rust parameter of the same name. null means "no filter" there
      // (Option<String> = None), which the SQL handles with `?1 IS NULL`.
      const rows = await invoke("list_entries", { kind: kind || null });
      setEntries(rows);
      setError("");
    } catch (e) {
      setError(String(e));
    }
  }, [kind]);

  // Which database file the Rust side opened, shown at the top, and the retention setting.
  useEffect(() => {
    invoke("db_path").then(setDbPath, (e) => setError(String(e)));
    invoke("get_retention_days").then(setRetentionDays, (e) => setError(String(e)));
  }, []);

  // Saves the new limit; the Rust side deletes what is already past it, so reload the list.
  const changeRetention = async (days) => {
    try {
      await invoke("set_retention_days", { days });
      setRetentionDays(days);
      await load();
    } catch (e) {
      setError(String(e));
    }
  };

  // Load now, and again every 2 s. Runs again whenever the filter changes.
  useEffect(() => {
    load();
    const timer = setInterval(load, REFRESH_MS);
    return () => clearInterval(timer);
  }, [load]);

  return (
    <main>
      <p>
        DB: <code>{dbPath}</code> · {entries.length} entries (max 200)
      </p>

      <label>
        Type:{" "}
        <select value={kind} onChange={(e) => setKind(e.target.value)}>
          <option value="">all</option>
          {KINDS.map((k) => (
            <option key={k} value={k}>
              {k}
            </option>
          ))}
        </select>
      </label>{" "}
      <label>
        Delete after:{" "}
        <select
          value={retentionDays ?? ""}
          disabled={retentionDays === null}
          onChange={(e) => changeRetention(Number(e.target.value))}
        >
          {retentionDays === null && <option value="">…</option>}
          {RETENTION_OPTIONS.map((o) => (
            <option key={o.days} value={o.days}>
              {o.label}
            </option>
          ))}
        </select>
      </label>{" "}
      <button onClick={load}>Refresh</button>

      {error && <p className="error">{error}</p>}

      <table>
        <thead>
          <tr>
            <th>type</th>
            <th>content</th>
            <th>file</th>
            <th>size</th>
            <th>created</th>
            <th>last used</th>
          </tr>
        </thead>
        <tbody>
          {entries.map((e) => (
            <tr key={e.id}>
              <td>{e.kind}</td>
              <td>
                <Content entry={e} />
              </td>
              <td>
                {e.file_path}
                {e.file_name && <div>{e.file_name}</div>}
                {e.mime_type && <div className="muted">{e.mime_type}</div>}
              </td>
              <td>{e.byte_size} B</td>
              <td>{formatTime(e.created_at)}</td>
              <td>{formatTime(e.last_used_at)}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </main>
  );
}

// What to show in the "content" column for each type.
function Content({ entry }) {
  if (entry.kind === "color") {
    // preview_text holds the color normalized to hex by the daemon.
    return (
      <span>
        <span className="swatch" style={{ background: entry.preview_text }} />
        {entry.preview_text} <span className="muted">({entry.text_content})</span>
      </span>
    );
  }
  // Text over 64 KB is stored in media/, so only preview_text is in the row.
  return <span className="text">{entry.text_content ?? entry.preview_text ?? ""}</span>;
}

// Timestamps are epoch milliseconds.
function formatTime(ms) {
  return new Date(ms).toLocaleString();
}

export default App;
