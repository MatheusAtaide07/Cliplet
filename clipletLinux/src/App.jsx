// Main window: sidebar (history, boards, settings), search and filters, and the entry list.
//
// How this page gets to the database
// ----------------------------------
// This component runs in Tauri's webview, which has no file or SQLite access. It reads and
// changes data by calling the Rust commands in src-tauri/src/lib.rs through `invoke`, wrapped in
// src/api.js:
//
//   api.search(query)  ->  invoke("search_entries", { query })  ->  Tauri IPC
//                      ->  SQL on ~/.local/share/cliplet/cliplet.db  ->  rows as JS objects
//
// The capture daemon and the cloud sync worker write to the same file. React isn't told about
// new rows, so the list (and the boards and devices) is re-fetched every 2 seconds.

import { useCallback, useEffect, useRef, useState } from "react";
import { api } from "./api";
import BoardDialog from "./components/BoardDialog";
import EntryRow from "./components/EntryRow";
import FilterBar from "./components/FilterBar";
import SettingsDialog from "./components/SettingsDialog";
import Sidebar from "./components/Sidebar";
import { dateRange } from "./format";
import { Icon } from "./icons";
import "./App.css";

const REFRESH_MS = 2000;
const SEARCH_DEBOUNCE_MS = 200;
const DELETE_ARM_MS = 3000;
const DOUBLE_CLICK_MS = 400;
const MAX_ROWS = 200;

function useDebounced(value, ms) {
  const [debounced, setDebounced] = useState(value);
  useEffect(() => {
    const t = setTimeout(() => setDebounced(value), ms);
    return () => clearTimeout(t);
  }, [value, ms]);
  return debounced;
}

export default function App() {
  // Filters
  const [text, setText] = useState("");
  const searchText = useDebounced(text, SEARCH_DEBOUNCE_MS);
  const [kind, setKind] = useState("");
  const [dateId, setDateId] = useState("");
  const [deviceId, setDeviceId] = useState("");
  const [boardId, setBoardId] = useState(null); // null = whole history

  // Data
  const [entries, setEntries] = useState([]);
  const [boards, setBoards] = useState([]);
  const [devices, setDevices] = useState([]);
  const [loaded, setLoaded] = useState(false);
  const [now, setNow] = useState(Date.now());
  const [dataDir, setDataDir] = useState("");
  const [dbPath, setDbPath] = useState("");
  const [retentionDays, setRetentionDays] = useState(null); // null until loaded
  const [error, setError] = useState("");

  // UI
  const [selectedId, setSelectedId] = useState(null);
  const [armedDeleteId, setArmedDeleteId] = useState(null);
  const [boardDialog, setBoardDialog] = useState(null); // { board, entry } while open
  const [settingsOpen, setSettingsOpen] = useState(false);
  const [toast, setToast] = useState(null);

  const searchRef = useRef(null);
  const requestId = useRef(0);
  const toastTimer = useRef(null);
  const armTimer = useRef(null);

  const notify = useCallback((message, tone = "ok") => {
    clearTimeout(toastTimer.current);
    setToast({ message, tone, key: Date.now() });
    toastTimer.current = setTimeout(() => setToast(null), tone === "error" ? 5000 : 2200);
  }, []);

  const fail = useCallback((e) => notify(String(e), "error"), [notify]);

  const load = useCallback(async () => {
    const id = ++requestId.current;
    // Rebuilt on every call so "Today" moves on at midnight.
    const query = {
      text: searchText.trim() || null,
      kind: kind || null,
      board_id: boardId,
      device_id: deviceId || null,
      ...dateRange(dateId),
    };
    try {
      const [rows, boardRows, deviceRows] = await Promise.all([
        api.search(query),
        api.listBoards(),
        api.listDevices(),
      ]);
      // A newer request was started meanwhile (filters changed): drop this answer.
      if (id !== requestId.current) return;
      setEntries(rows);
      setBoards(boardRows);
      setDevices(deviceRows);
      setNow(Date.now());
      setLoaded(true);
      setError("");
    } catch (e) {
      if (id === requestId.current) setError(String(e));
    }
  }, [searchText, kind, boardId, deviceId, dateId]);

  useEffect(() => {
    api.dbPath().then(setDbPath, fail);
    api.dataDir().then(setDataDir, fail);
    api.getRetentionDays().then(setRetentionDays, fail);
  }, [fail]);

  // Load now, and again every 2 s. Runs again whenever a filter changes.
  useEffect(() => {
    load();
    const timer = setInterval(load, REFRESH_MS);
    return () => clearInterval(timer);
  }, [load]);

  // The board being viewed was deleted (here or on another device).
  useEffect(() => {
    if (boardId && loaded && !boards.some((b) => b.id === boardId)) setBoardId(null);
  }, [boards, boardId, loaded]);

  // ---- Entry actions ------------------------------------------------------------------------

  const copy = useCallback(
    async (entry) => {
      // Received from another computer, file not here yet.
      if (entry.sync_status === "remote_only" || entry.sync_status === "pending_download") {
        try {
          await api.queueDownload(entry.id);
          notify("Downloading from the cloud. Copy it again when it's done.");
          load();
        } catch (e) {
          fail(e);
        }
        return;
      }
      try {
        await api.copyEntry(entry.id);
        notify("Copied to clipboard");
        load();
      } catch (e) {
        fail(e);
      }
    },
    [load, notify, fail],
  );

  // Copying moves the entry to the top, so the second click of a double click would land on
  // whichever row took its place: ignore it.
  const lastClickCopy = useRef(-Infinity);
  const copyOnClick = useCallback(
    (entry) => {
      const elapsed = performance.now() - lastClickCopy.current;
      lastClickCopy.current = performance.now();
      if (elapsed > DOUBLE_CLICK_MS) copy(entry);
    },
    [copy],
  );

  const remove = useCallback(
    async (entry) => {
      clearTimeout(armTimer.current);
      // First press arms the button, the second one deletes.
      if (armedDeleteId !== entry.id) {
        setArmedDeleteId(entry.id);
        armTimer.current = setTimeout(() => setArmedDeleteId(null), DELETE_ARM_MS);
        return;
      }
      setArmedDeleteId(null);
      try {
        await api.deleteEntry(entry.id);
        setEntries((list) => list.filter((e) => e.id !== entry.id));
        notify("Entry deleted");
        load();
      } catch (e) {
        fail(e);
      }
    },
    [armedDeleteId, load, notify, fail],
  );

  const upload = useCallback(
    async (entry) => {
      try {
        await api.queueUpload(entry.id);
        const status = await api.syncStatus().catch(() => null);
        notify(
          status?.state === "not_configured"
            ? "Queued. Connect your Supabase project in Settings to upload it."
            : "Queued for upload to the cloud",
        );
        load();
      } catch (e) {
        fail(e);
      }
    },
    [load, notify, fail],
  );

  const download = useCallback(
    async (entry) => {
      try {
        await api.queueDownload(entry.id);
        notify("Downloading from the cloud");
        load();
      } catch (e) {
        fail(e);
      }
    },
    [load, notify, fail],
  );

  const toggleBoard = useCallback(
    async (entry, board) => {
      const inBoard = entry.board_ids.includes(board.id);
      // Show the change right away; the reload confirms it.
      setEntries((list) =>
        list.map((e) =>
          e.id === entry.id
            ? {
                ...e,
                board_ids: inBoard
                  ? e.board_ids.filter((b) => b !== board.id)
                  : [...e.board_ids, board.id],
              }
            : e,
        ),
      );
      try {
        if (inBoard) await api.removeFromBoard(entry.id, board.id);
        else await api.addToBoard(entry.id, board.id);
      } catch (e) {
        fail(e);
      }
      load();
    },
    [load, fail],
  );

  const openLink = useCallback(
    (entry) => api.openLink((entry.text_content ?? entry.preview_text ?? "").trim()).catch(fail),
    [fail],
  );

  const newBoardFor = useCallback((entry) => setBoardDialog({ board: null, entry }), []);

  // ---- Boards --------------------------------------------------------------------------------

  const saveBoard = async (name, color) => {
    const { board, entry } = boardDialog;
    if (board) {
      await api.updateBoard(board.id, name, color);
      notify("Board saved");
    } else {
      const created = await api.createBoard(name, color);
      if (entry) await api.addToBoard(entry.id, created.id);
      notify(entry ? `Added to ${created.name}` : `Board ${created.name} created`);
    }
    setBoardDialog(null);
    load();
  };

  const deleteBoard = async () => {
    const { board } = boardDialog;
    await api.deleteBoard(board.id);
    if (boardId === board.id) setBoardId(null);
    setBoardDialog(null);
    notify(`Board ${board.name} deleted`);
    load();
  };

  const changeRetention = async (days) => {
    try {
      const deleted = await api.setRetentionDays(days);
      setRetentionDays(days);
      notify(deleted ? `Setting saved, ${deleted} old entries removed` : "Setting saved");
      load();
    } catch (e) {
      fail(e);
    }
  };

  const clearFilters = () => {
    setText("");
    setKind("");
    setDateId("");
    setDeviceId("");
  };

  // ---- Keyboard ------------------------------------------------------------------------------
  // Ctrl+F or / focuses the search; Up/Down pick an entry (also while typing in the search);
  // Enter copies it; Delete deletes it (press twice).

  const dialogOpen = boardDialog !== null || settingsOpen;
  useEffect(() => {
    if (dialogOpen) return undefined;
    const onKey = (e) => {
      const target = e.target;
      const inSearch = target === searchRef.current;
      const inField = !inSearch && target.closest?.("input, textarea, select, .menu");
      if ((e.ctrlKey && e.key.toLowerCase() === "f") || (e.key === "/" && !inField && !inSearch)) {
        e.preventDefault();
        searchRef.current?.focus();
        searchRef.current?.select();
        return;
      }
      if (inField || e.ctrlKey || e.altKey || e.metaKey) return;
      // Enter / Delete on a focused button belong to that button.
      const onButton = Boolean(target.closest?.("button, a"));
      const index = entries.findIndex((x) => x.id === selectedId);
      if (e.key === "ArrowDown" || e.key === "ArrowUp") {
        e.preventDefault();
        if (!entries.length) return;
        const next =
          index === -1
            ? 0
            : Math.min(entries.length - 1, Math.max(0, index + (e.key === "ArrowDown" ? 1 : -1)));
        setSelectedId(entries[next].id);
      } else if (e.key === "Enter" && !onButton && (index !== -1 || (inSearch && entries.length))) {
        e.preventDefault();
        copy(entries[index === -1 ? 0 : index]);
      } else if (e.key === "Delete" && !inSearch && !onButton && index !== -1) {
        e.preventDefault();
        remove(entries[index]);
      } else if (e.key === "Escape" && !inSearch) {
        setSelectedId(null);
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [dialogOpen, entries, selectedId, copy, remove]);

  // ---- Render --------------------------------------------------------------------------------

  const board = boards.find((b) => b.id === boardId);
  const filtered = Boolean(searchText.trim() || kind || dateId || deviceId);

  return (
    <div className="app">
      <Sidebar
        boards={boards}
        boardId={boardId}
        onSelectBoard={(id) => {
          setBoardId(id);
          setSelectedId(null);
        }}
        onNewBoard={() => setBoardDialog({ board: null, entry: null })}
        onEditBoard={(b) => setBoardDialog({ board: b, entry: null })}
        onOpenSettings={() => setSettingsOpen(true)}
      />

      <main className="main">
        <FilterBar
          ref={searchRef}
          text={text}
          onText={setText}
          kind={kind}
          onKind={setKind}
          dateId={dateId}
          onDate={setDateId}
          deviceId={deviceId}
          onDevice={setDeviceId}
          devices={devices}
          onClear={clearFilters}
        >
          <header className="main-head">
            {board && (
              <div className="title">
                <span className="dot dot-lg" style={{ background: board.color }} />
                <h1>{board.name}</h1>
                <button
                  className="icon-btn"
                  onClick={() => setBoardDialog({ board, entry: null })}
                  title="Edit board"
                  aria-label="Edit board"
                >
                  <Icon name="pencil" size={16} />
                </button>
              </div>
            )}
            {loaded && (
              <span className="result-count">
                {entries.length >= MAX_ROWS
                  ? `Latest ${MAX_ROWS} entries`
                  : `${entries.length} ${entries.length === 1 ? "entry" : "entries"}`}
              </span>
            )}
          </header>
        </FilterBar>

        {error && (
          <div className="banner" role="alert">
            <Icon name="alert" />
            <span>{error}</span>
            <button className="btn btn-small btn-blue" onClick={load}>
              Retry
            </button>
          </div>
        )}

        {loaded && entries.length === 0 ? (
          <EmptyState board={board} filtered={filtered} onClear={clearFilters} />
        ) : (
          <ul className="entry-list" role="listbox" aria-label="Clipboard entries">
            {entries.map((e) => (
              <EntryRow
                key={e.id}
                entry={e}
                selected={e.id === selectedId}
                armedDelete={e.id === armedDeleteId}
                boards={boards}
                dataDir={dataDir}
                now={now}
                onSelect={setSelectedId}
                onCopy={copyOnClick}
                onDelete={remove}
                onUpload={upload}
                onDownload={download}
                onToggleBoard={toggleBoard}
                onNewBoard={newBoardFor}
                onOpenLink={openLink}
              />
            ))}
          </ul>
        )}
      </main>

      {boardDialog && (
        <BoardDialog
          board={boardDialog.board}
          onSave={saveBoard}
          onDelete={deleteBoard}
          onClose={() => setBoardDialog(null)}
        />
      )}
      {settingsOpen && (
        <SettingsDialog
          retentionDays={retentionDays}
          onRetention={changeRetention}
          dbPath={dbPath}
          notify={notify}
          onClose={() => setSettingsOpen(false)}
        />
      )}

      {toast && (
        <div key={toast.key} className={`toast toast-${toast.tone}`} role="status">
          <Icon name={toast.tone === "error" ? "alert" : "check"} size={16} />
          {toast.message}
        </div>
      )}
    </div>
  );
}

function EmptyState({ board, filtered, onClear }) {
  let title;
  let body;
  if (filtered) {
    title = "No entries match";
    body = "Try other words or remove some filters.";
  } else if (board) {
    title = "This board is empty";
    body = "Use the bookmark button on any entry to add it here.";
  } else {
    title = "Nothing copied yet";
    body = "Copy text, a link, a color, an image or a file and it shows up here. The Cliplet daemon must be running to capture it.";
  }
  return (
    <div className="empty">
      <span className="empty-icon">
        <Icon name={filtered ? "search" : board ? "bookmark" : "copy"} size={26} />
      </span>
      <h2>{title}</h2>
      <p>{body}</p>
      {filtered && (
        <button className="btn btn-blue" onClick={onClear}>
          Clear filters
        </button>
      )}
    </div>
  );
}
