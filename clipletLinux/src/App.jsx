// The side panel: search, boards and filters on top, and the entries as a grid of squares.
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
// new rows, so the list (and the boards and devices) is re-fetched every 2 seconds while the
// panel is open.

import { useCallback, useEffect, useRef, useState } from "react";
import { api } from "./api";
import BoardBar from "./components/BoardBar";
import BoardDialog from "./components/BoardDialog";
import EntryCard from "./components/EntryCard";
import FilterBar from "./components/FilterBar";
import SelectionBar from "./components/SelectionBar";
import SettingsDialog from "./components/SettingsDialog";
import { dateRange } from "./format";
import { Icon } from "./icons";
import "./App.css";

const REFRESH_MS = 2000;
const SEARCH_DEBOUNCE_MS = 200;
const DELETE_ARM_MS = 3000;
const PICKED = "picked"; // armedDeleteId while deleting the picked entries is armed
const COLUMNS = 2; // same as .entry-grid in App.css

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
  const [open, setOpen] = useState(false); // the panel is on screen
  const [selectedId, setSelectedId] = useState(null);
  // Selection mode: the entries picked so far, in order; null outside it. They stay picked while
  // the search or filters change, so entries can be gathered from several searches.
  const [picked, setPicked] = useState(null);
  const [armedDeleteId, setArmedDeleteId] = useState(null);
  const [boardDialog, setBoardDialog] = useState(null); // { board, entry } while open
  const [settingsOpen, setSettingsOpen] = useState(false);
  const [toast, setToast] = useState(null);

  const searchRef = useRef(null);
  const gridRef = useRef(null);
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

  // Load now, and again every 2 s. Runs again whenever a filter changes or the panel opens.
  useEffect(() => {
    if (!open) return undefined;
    load();
    const timer = setInterval(load, REFRESH_MS);
    return () => clearInterval(timer);
  }, [load, open]);

  // The board being viewed was deleted (here or on another device).
  useEffect(() => {
    if (boardId && loaded && !boards.some((b) => b.id === boardId)) setBoardId(null);
  }, [boards, boardId, loaded]);

  const clearFilters = useCallback(() => {
    setText("");
    setKind("");
    setDateId("");
    setDeviceId("");
  }, []);

  const hide = useCallback(() => api.hidePanel().catch(fail), [fail]);

  // Every opening starts fresh: whole history, no filters, at the top. An open dialog stays, so
  // the user can leave to copy a key or URL from the browser and come back to it.
  useEffect(() => {
    let live = true;
    const onToggle = (visible) => {
      if (!live) return;
      setOpen(visible);
      if (visible) return;
      clearFilters();
      setBoardId(null);
      setSelectedId(null);
      setPicked(null);
      setArmedDeleteId(null);
      setToast(null);
      gridRef.current?.scrollTo(0, 0);
    };
    const stop = api.onPanelToggle(onToggle);
    api.panelVisible().then((visible) => visible && onToggle(true), fail);
    return () => {
      live = false;
      stop();
    };
  }, [clearFilters, fail]);

  // ---- Entry actions ------------------------------------------------------------------------

  const copyAll = useCallback(
    async (list) => {
      // Received from another computer, file not here yet.
      const missing = list.filter(
        (e) => e.sync_status === "remote_only" || e.sync_status === "pending_download",
      );
      try {
        if (missing.length) {
          for (const e of missing) await api.queueDownload(e.id);
          notify("Downloading from the cloud. Copy again when it's done.");
          load();
          return;
        }
        await api.copyEntries(list.map((e) => e.id));
        await api.hidePanel();
      } catch (e) {
        fail(e);
      }
    },
    [load, notify, fail],
  );
  const copy = useCallback((entry) => copyAll([entry]), [copyAll]);

  // The first press arms the button (`armId`), the second one deletes.
  const removeAll = useCallback(
    async (list, armId) => {
      clearTimeout(armTimer.current);
      if (armedDeleteId !== armId) {
        setArmedDeleteId(armId);
        armTimer.current = setTimeout(() => setArmedDeleteId(null), DELETE_ARM_MS);
        return;
      }
      setArmedDeleteId(null);
      try {
        const ids = list.map((e) => e.id);
        const deleted = await api.deleteEntries(ids);
        setEntries((all) => all.filter((e) => !ids.includes(e.id)));
        setPicked(null);
        notify(deleted === 1 ? "Entry deleted" : `${deleted} entries deleted`);
      } catch (e) {
        fail(e);
      }
      load();
    },
    [armedDeleteId, load, notify, fail],
  );
  const remove = useCallback((entry) => removeAll([entry], entry.id), [removeAll]);

  /** Adds the entry to the picked ones or takes it out, entering selection mode if needed. */
  const togglePick = useCallback((entry) => {
    setArmedDeleteId(null);
    setPicked((list) =>
      list?.some((e) => e.id === entry.id)
        ? list.filter((e) => e.id !== entry.id)
        : [...(list ?? []), entry],
    );
  }, []);

  const toggleSelecting = () => {
    setArmedDeleteId(null);
    setPicked((list) => (list ? null : []));
  };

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
    // The browser opens behind the panel, so get out of its way.
    (entry) =>
      api.openLink((entry.text_content ?? entry.preview_text ?? "").trim()).then(hide).catch(fail),
    [hide, fail],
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

  // ---- Keyboard ------------------------------------------------------------------------------
  // Typing searches. Arrows pick an entry, also from the search (Left/Right only while it is
  // empty); Enter copies it; Delete deletes it (press twice); Esc closes the panel.
  // In selection mode Space picks the entry, Enter and Delete act on all the picked ones, and Esc
  // leaves the mode.

  // The first entry is the default pick until the user chooses another.
  const activeId = entries.some((e) => e.id === selectedId) ? selectedId : entries[0]?.id;

  const selecting = picked !== null;
  // As last loaded: a picked entry may have been downloaded since.
  const picks = (picked ?? []).map((p) => entries.find((e) => e.id === p.id) ?? p);

  const dialogOpen = boardDialog !== null || settingsOpen;

  useEffect(() => {
    if (open && !dialogOpen) searchRef.current?.focus();
  }, [open, dialogOpen]);

  useEffect(() => {
    if (selectedId) gridRef.current?.querySelector(".selected")?.scrollIntoView({ block: "nearest" });
  }, [selectedId]);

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
      if (e.key === "Escape") {
        e.preventDefault();
        if (selecting) toggleSelecting();
        else hide();
        return;
      }
      if (inField || e.ctrlKey || e.altKey || e.metaKey) return;
      // Enter / Delete on a focused button belong to that button.
      const onButton = Boolean(target.closest?.("button, a"));
      const editing = inSearch && text !== "";
      if (selecting && !onButton && (e.key === "Enter" || (e.key === "Delete" && !editing))) {
        e.preventDefault();
        if (!picks.length) return;
        if (e.key === "Enter") copyAll(picks);
        else removeAll(picks, PICKED);
        return;
      }
      const index = entries.findIndex((x) => x.id === activeId);
      if (index === -1) return;
      const step = { ArrowDown: COLUMNS, ArrowUp: -COLUMNS, ArrowRight: 1, ArrowLeft: -1 }[e.key];
      if (step) {
        if (editing && Math.abs(step) === 1) return;
        e.preventDefault();
        const next = Math.min(entries.length - 1, index + step);
        if (next >= 0) setSelectedId(entries[next].id);
      } else if (selecting && e.key === " " && !editing && !onButton) {
        e.preventDefault();
        togglePick(entries[index]);
      } else if (e.key === "Enter" && !onButton) {
        e.preventDefault();
        copy(entries[index]);
      } else if (e.key === "Delete" && !editing && !onButton) {
        e.preventDefault();
        remove(entries[index]);
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  });

  // ---- Render --------------------------------------------------------------------------------

  const board = boards.find((b) => b.id === boardId);
  const filtered = Boolean(searchText.trim() || kind || dateId || deviceId);

  return (
    // The root covers the screen; a click outside the panel closes it.
    <div className="panel-root" onMouseDown={(e) => e.target === e.currentTarget && hide()}>
      <main className={`panel${open ? " open" : ""}${selecting ? " selecting" : ""}`} aria-label="Clipboard history">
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
          action={
            <div className="head-actions">
              <button
                className={`icon-btn${selecting ? " on" : ""}`}
                onClick={toggleSelecting}
                title="Select several entries (or Ctrl+click them)"
                aria-label="Select several entries"
                aria-pressed={selecting}
              >
                <Icon name="select" />
              </button>
              <button
                className="icon-btn"
                onClick={() => setSettingsOpen(true)}
                title="Settings"
                aria-label="Settings"
              >
                <Icon name="sliders" />
              </button>
            </div>
          }
        >
          <BoardBar
            boards={boards}
            boardId={boardId}
            onSelectBoard={(id) => {
              setBoardId(id);
              setSelectedId(null);
            }}
            onNewBoard={() => setBoardDialog({ board: null, entry: null })}
            onEditBoard={(b) => setBoardDialog({ board: b, entry: null })}
          />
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
          <ul
            className="entry-grid"
            role="listbox"
            aria-label="Clipboard entries"
            aria-multiselectable={selecting}
            ref={gridRef}
          >
            {entries.map((e) => (
              <EntryCard
                key={e.id}
                entry={e}
                selected={e.id === activeId}
                selecting={selecting}
                pickNumber={picks.findIndex((p) => p.id === e.id) + 1}
                onPick={togglePick}
                armedDelete={e.id === armedDeleteId}
                boards={boards}
                dataDir={dataDir}
                now={now}
                onSelect={setSelectedId}
                onCopy={copy}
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

        {selecting && (
          <SelectionBar
            picks={picks}
            hiddenCount={picks.filter((p) => !entries.some((e) => e.id === p.id)).length}
            armedDelete={armedDeleteId === PICKED}
            onCopy={() => copyAll(picks)}
            onDelete={() => removeAll(picks, PICKED)}
            onCancel={toggleSelecting}
          />
        )}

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
      </main>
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
