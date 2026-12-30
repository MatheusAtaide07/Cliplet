import { memo, useEffect, useLayoutEffect, useRef, useState } from "react";
import { mediaUrl } from "../api";
import { formatBytes, fullDate, platformLabel, relativeTime } from "../format";
import { Icon, KIND_ICONS } from "../icons";

/**
 * One history entry as a square: its content, details below and the actions on hover. A click
 * copies it; in selection mode, or with Ctrl, it picks it (`pickNumber`: its place, 0 = not picked).
 */
function EntryCard({
  entry,
  selected,
  selecting,
  pickNumber,
  armedDelete,
  boards,
  dataDir,
  now,
  onSelect,
  onPick,
  onCopy,
  onDelete,
  onUpload,
  onDownload,
  onToggleBoard,
  onNewBoard,
  onOpenLink,
}) {
  const closingMenu = useRef(false);
  const [menuOpen, setMenuOpen] = useState(false);

  const entryBoards = boards.filter((b) => entry.board_ids.includes(b.id));
  const status = entry.sync_status;
  const failed = Boolean(entry.sync_error);
  const isLocal = status === "local_only";
  const cloudOnly = status === "remote_only";

  return (
    <li
      className={`entry entry-${entry.kind}${selected ? " selected" : ""}${menuOpen ? " menu-open" : ""}${pickNumber ? " picked" : ""}`}
      onMouseDown={() => {
        // A click that only dismisses an open board menu must not replace the clipboard.
        closingMenu.current = document.querySelector(".menu") !== null;
        onSelect(entry.id);
      }}
      onClick={(e) => {
        if (closingMenu.current) return;
        if (selecting || e.ctrlKey) onPick(entry);
        else onCopy(entry);
      }}
      aria-selected={selecting ? pickNumber > 0 : selected}
      role="option"
    >
      <CardContent entry={entry} dataDir={dataDir} />

      <div className="meta">
        <Icon name={KIND_ICONS[entry.kind] ?? "unknown"} size={13} />
        <span
          className="meta-time"
          title={`${fullDate(entry.last_used_at)}\n${formatBytes(entry.byte_size)}, ${platformLabel(entry.device_platform)} (${entry.device_name})`}
        >
          {relativeTime(entry.last_used_at, now)}
        </span>
        {entryBoards.map((b) => (
          <span key={b.id} className="dot" style={{ background: b.color }} title={b.name} />
        ))}
        <SyncMark status={status} failed={failed} error={entry.sync_error} />
      </div>

      {selecting ? (
        <span className="pick-mark" aria-hidden="true">
          {pickNumber || null}
        </span>
      ) : (
        <div
          className="actions"
          onMouseDown={(e) => e.stopPropagation()}
          onClick={(e) => e.stopPropagation()}
        >
          {entry.kind === "link" && (
            <button
              className="icon-btn tint-blue"
              onClick={() => onOpenLink(entry)}
              title="Open in browser"
              aria-label="Open link in browser"
            >
              <Icon name="external" />
            </button>
          )}
          <div className="menu-anchor">
            <button
              className={`icon-btn tint-green${entryBoards.length ? " on" : ""}`}
              onClick={() => setMenuOpen((o) => !o)}
              title="Add to board"
              aria-label="Add to board"
              aria-haspopup="menu"
              aria-expanded={menuOpen}
            >
              <Icon name="bookmark" />
            </button>
            {menuOpen && (
              <BoardMenu
                boards={boards}
                entry={entry}
                onToggle={(b) => onToggleBoard(entry, b)}
                onNewBoard={() => {
                  setMenuOpen(false);
                  onNewBoard(entry);
                }}
                onClose={() => setMenuOpen(false)}
              />
            )}
          </div>
          {isLocal && (
            <button
              className="icon-btn tint-violet"
              onClick={() => onUpload(entry)}
              title="Send to cloud"
              aria-label="Send to cloud"
            >
              <Icon name="cloudUp" />
            </button>
          )}
          {cloudOnly && (
            <button
              className="icon-btn tint-blue"
              onClick={() => onDownload(entry)}
              title="Download to this computer"
              aria-label="Download to this computer"
            >
              <Icon name="cloudDown" />
            </button>
          )}
          <button
            className={`icon-btn tint-red${armedDelete ? " armed" : ""}`}
            onClick={() => onDelete(entry)}
            title={armedDelete ? "Click again to delete" : "Delete"}
            aria-label={armedDelete ? "Confirm delete" : "Delete"}
          >
            <Icon name="trash" />
            {armedDelete && <span className="armed-label">Delete?</span>}
          </button>
        </div>
      )}
    </li>
  );
}

/** Where the entry is in the cloud sync. Nothing for entries that never leave this computer. */
const SYNC_MARKS = {
  pending_upload: ["queued", "cloudUp", "Waiting for the cloud sync to upload it"],
  synced: ["synced", "cloudCheck", "In cloud"],
  pending_download: ["downloading", "cloudDown", "Being downloaded from the cloud"],
  remote_only: ["remote", "cloudDown", "Cloud only. Large file: download it to copy it"],
};

function SyncMark({ status, failed, error }) {
  let [tone, icon, label] = SYNC_MARKS[status] ?? [];
  if (failed && (status === "pending_upload" || status === "remote_only")) {
    tone = "failed";
    icon = "alert";
    label = `${status === "pending_upload" ? "Upload" : "Download"} failed: ${error}`;
  }
  if (!tone) return null;
  return (
    <span className={`sync-mark ${tone}`} title={label} role="img" aria-label={label}>
      <Icon name={icon} size={14} />
    </span>
  );
}

/** What fills the square: the image or color itself, or the text, link or file name. */
function CardContent({ entry, dataDir }) {
  const src = entry.kind === "image" ? mediaUrl(dataDir, entry.file_path) : null;
  const [failedSrc, setFailedSrc] = useState(null);
  const text = entry.text_content ?? entry.preview_text ?? "";

  if (src && src !== failedSrc) {
    return (
      <img
        className="card-image"
        src={src}
        alt={entry.file_name ?? "Image"}
        loading="lazy"
        draggable={false}
        onError={() => setFailedSrc(src)}
      />
    );
  }
  switch (entry.kind) {
    case "color": {
      const hex = entry.preview_text ?? "";
      const original = entry.text_content?.trim();
      return (
        <div className="card-color" style={{ background: hex }}>
          <code>{hex}</code>
          {original && original.toLowerCase() !== hex.toLowerCase() && <code>{original}</code>}
        </div>
      );
    }
    case "text":
    case "link":
      // The square shows a few lines; don't lay out up to 64 KB for them.
      return <div className="card-text">{text.slice(0, 600)}</div>;
    default: {
      // Files, unrecognized data, and images whose file isn't here (cloud only) or can't be shown.
      const name = {
        image: entry.file_name ?? "Image",
        file: entry.file_name ?? entry.preview_text ?? "File",
      }[entry.kind];
      return (
        <div className="card-file">
          <span className={`kind-tile kind-${entry.kind}`}>
            <Icon name={KIND_ICONS[entry.kind] ?? "unknown"} size={20} />
          </span>
          <span className="card-name">{name ?? "Unrecognized data"}</span>
          <span className="muted">{entry.mime_type ?? "unknown format"}</span>
        </div>
      );
    }
  }
}

function BoardMenu({ boards, entry, onToggle, onNewBoard, onClose }) {
  const ref = useRef(null);

  // Fixed, so the grid doesn't clip it: under its button, moved to stay inside the panel.
  const [position, setPosition] = useState({ visibility: "hidden" });
  useLayoutEffect(() => {
    const menu = ref.current.getBoundingClientRect();
    const anchor = ref.current.parentElement.getBoundingClientRect();
    const panel = ref.current.closest(".panel").getBoundingClientRect();
    setPosition({
      left: Math.max(panel.left + 8, Math.min(anchor.left, panel.right - menu.width - 8)),
      top: Math.max(8, Math.min(anchor.bottom + 6, panel.bottom - menu.height - 8)),
    });
  }, []);

  useEffect(() => {
    const onDown = (e) => {
      if (!ref.current?.contains(e.target)) onClose();
    };
    const onKey = (e) => {
      if (e.key === "Escape") {
        e.stopPropagation();
        onClose();
      }
    };
    // Scrolling the grid would leave the menu behind.
    const onScroll = (e) => {
      if (!ref.current?.contains(e.target)) onClose();
    };
    document.addEventListener("mousedown", onDown);
    document.addEventListener("scroll", onScroll, true);
    window.addEventListener("keydown", onKey, true);
    return () => {
      document.removeEventListener("mousedown", onDown);
      document.removeEventListener("scroll", onScroll, true);
      window.removeEventListener("keydown", onKey, true);
    };
  }, [onClose]);

  return (
    <div className="menu" role="menu" ref={ref} style={position}>
      <div className="menu-title">Boards</div>
      {boards.length === 0 && <p className="menu-empty">No boards yet.</p>}
      {boards.map((b) => {
        const inBoard = entry.board_ids.includes(b.id);
        return (
          <button
            key={b.id}
            className="menu-item"
            role="menuitemcheckbox"
            aria-checked={inBoard}
            onClick={() => onToggle(b)}
          >
            <span className="dot" style={{ background: b.color }} />
            <span className="nav-label">{b.name}</span>
            <span className={`check${inBoard ? " on" : ""}`}>
              {inBoard && <Icon name="check" size={13} />}
            </span>
          </button>
        );
      })}
      <button className="menu-item menu-new" onClick={onNewBoard}>
        <Icon name="plus" size={15} />
        New board
      </button>
    </div>
  );
}

export default memo(EntryCard);
