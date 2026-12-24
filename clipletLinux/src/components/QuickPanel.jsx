import { useCallback, useEffect, useRef, useState } from "react";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { api } from "../api";
import { relativeTime } from "../format";
import { Icon, KIND_ICONS } from "../icons";
import { Preview } from "./EntryRow";

const COUNT = 5;

/**
 * The `cliplet --quick` panel: the last 5 entries, most recently used first.
 * 1–5 or ↑/↓ + Enter or a click puts one on the clipboard; Esc, a click outside the panel, or
 * (floating window only) losing focus closes it.
 */
export default function QuickPanel() {
  const [entries, setEntries] = useState(null);
  const [dataDir, setDataDir] = useState(null);
  const [selected, setSelected] = useState(0);
  const [error, setError] = useState(null);
  const busy = useRef(false);
  const panelRef = useRef(null);
  const now = Date.now();

  useEffect(() => {
    Promise.all([api.search({ limit: COUNT }), api.dataDir()])
      .then(([rows, dir]) => {
        setEntries(rows);
        setDataDir(dir);
      })
      .catch((e) => {
        setEntries([]);
        setError(String(e));
      });
    panelRef.current?.focus();
  }, []);

  const close = useCallback(() => {
    if (!busy.current) api.quickClose();
  }, []);

  const pick = useCallback(async (entry) => {
    if (!entry || busy.current) return;
    busy.current = true;
    try {
      await api.quickPick(entry.id);
    } catch (e) {
      busy.current = false;
      setError(String(e));
    }
  }, []);

  useEffect(() => {
    const onKey = (e) => {
      if (e.key === "Escape") {
        e.preventDefault();
        close();
        return;
      }
      if (!entries?.length) return;
      const n = Number(e.key);
      if (Number.isInteger(n) && n >= 1 && n <= entries.length) {
        e.preventDefault();
        pick(entries[n - 1]);
      } else if (e.key === "ArrowDown") {
        e.preventDefault();
        setSelected((i) => (i + 1) % entries.length);
      } else if (e.key === "ArrowUp") {
        e.preventDefault();
        setSelected((i) => (i - 1 + entries.length) % entries.length);
      } else if (e.key === "Enter") {
        e.preventDefault();
        pick(entries[selected]);
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [entries, selected, pick, close]);

  // The floating fallback closes when it loses focus, like a popup menu. The docked overlay
  // covers the screen and holds the keyboard, so it closes on a click outside the panel instead.
  useEffect(() => {
    if (!document.documentElement.classList.contains("quick-floating")) return;
    const unlisten = getCurrentWindow().onFocusChanged(({ payload: focused }) => {
      if (!focused) close();
    });
    return () => {
      unlisten.then((f) => f());
    };
  }, [close]);

  return (
    <div className="quick-root" onMouseDown={(e) => e.target === e.currentTarget && close()}>
      <section
        className="quick-panel"
        ref={panelRef}
        tabIndex={-1}
        aria-label="Recent clipboard entries"
      >
        <header className="quick-header">
          <span>Recent</span>
          <span className="quick-hint">
            <kbd>1</kbd>–<kbd>{COUNT}</kbd> copy · <kbd>Esc</kbd> close
          </span>
        </header>

        {error && <p className="quick-error">{error}</p>}

        {entries && entries.length === 0 && !error && (
          <p className="quick-empty">Nothing copied yet</p>
        )}

        {entries && entries.length > 0 && (
          <ol className="quick-list" role="listbox">
            {entries.map((entry, i) => (
              <li
                key={entry.id}
                className={`quick-row${i === selected ? " selected" : ""}`}
                role="option"
                aria-selected={i === selected}
                onMouseEnter={() => setSelected(i)}
                onClick={() => pick(entry)}
              >
                <kbd className="quick-num">{i + 1}</kbd>
                <div className={`kind-tile kind-${entry.kind}`} title={entry.kind}>
                  <Icon name={KIND_ICONS[entry.kind] ?? "unknown"} size={16} />
                </div>
                <div className="quick-main">
                  <Preview entry={entry} dataDir={dataDir} />
                  <span className="quick-time">{relativeTime(entry.last_used_at, now)}</span>
                </div>
              </li>
            ))}
          </ol>
        )}
      </section>
    </div>
  );
}
