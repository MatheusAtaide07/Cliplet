import { memo, useEffect, useRef, useState } from "react";
import { mediaUrl } from "../api";
import { formatBytes, fullDate, platformLabel, relativeTime } from "../format";
import { Icon, KIND_ICONS } from "../icons";

/** One history entry: type tile (or the image itself), preview, details and the actions on it. A click copies it. */
function EntryRow({
  entry,
  selected,
  armedDelete,
  boards,
  dataDir,
  now,
  onSelect,
  onCopy,
  onDelete,
  onUpload,
  onDownload,
  onToggleBoard,
  onNewBoard,
  onOpenLink,
}) {
  const ref = useRef(null);
  const closingMenu = useRef(false);
  const [menuOpen, setMenuOpen] = useState(false);

  useEffect(() => {
    if (selected) ref.current?.scrollIntoView({ block: "nearest" });
  }, [selected]);

  const entryBoards = boards.filter((b) => entry.board_ids.includes(b.id));
  const status = entry.sync_status;
  const failed = Boolean(entry.sync_error);
  const isLocal = status === "local_only";
  const cloudOnly = status === "remote_only";

  return (
    <li
      ref={ref}
      className={`entry${selected ? " selected" : ""}${menuOpen ? " menu-open" : ""}`}
      onMouseDown={() => {
        // A click that only dismisses an open board menu must not replace the clipboard.
        closingMenu.current = document.querySelector(".menu") !== null;
        onSelect(entry.id);
      }}
      onClick={() => {
        if (!closingMenu.current) onCopy(entry);
      }}
      aria-selected={selected}
      role="option"
    >
      <KindTile entry={entry} dataDir={dataDir} iconSize={18} />

      <div className="entry-main">
        <Preview entry={entry} />
        <div className="meta">
          <span title={fullDate(entry.last_used_at)}>{relativeTime(entry.last_used_at, now)}</span>
          <span className="sep" />
          <span>{formatBytes(entry.byte_size)}</span>
          <span className="sep" />
          <span className="meta-device" title={entry.device_name}>
            {platformLabel(entry.device_platform)}
          </span>
          {entryBoards.map((b) => (
            <span key={b.id} className="board-tag" style={{ "--board": b.color }}>
              {b.name}
            </span>
          ))}
          <SyncTag status={status} failed={failed} error={entry.sync_error} />
        </div>
      </div>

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
    </li>
  );
}

/** Where the entry is in the cloud sync. Nothing for entries that never leave this computer. */
function SyncTag({ status, failed, error }) {
  if (failed && status === "pending_upload") {
    return (
      <span className="status-tag failed" title={error}>
        <Icon name="alert" size={13} />
        Upload failed
      </span>
    );
  }
  if (failed && status === "remote_only") {
    return (
      <span className="status-tag failed" title={error}>
        <Icon name="alert" size={13} />
        Download failed
      </span>
    );
  }
  switch (status) {
    case "pending_upload":
      return (
        <span className="status-tag queued" title="Waiting for the cloud sync to upload it">
          <Icon name="cloudUp" size={13} />
          Queued
        </span>
      );
    case "synced":
      return (
        <span className="status-tag synced">
          <Icon name="cloudCheck" size={13} />
          In cloud
        </span>
      );
    case "pending_download":
      return (
        <span className="status-tag downloading" title="Being downloaded from the cloud">
          <Icon name="cloudDown" size={13} />
          Downloading
        </span>
      );
    case "remote_only":
      return (
        <span className="status-tag remote" title="Large file: download it to copy it">
          <Icon name="cloudDown" size={13} />
          Cloud only
        </span>
      );
    default:
      return null;
  }
}

/** The type icon; for images, the image itself. */
export function KindTile({ entry, dataDir, iconSize }) {
  const src = entry.kind === "image" ? mediaUrl(dataDir, entry.file_path) : null;
  const [failedSrc, setFailedSrc] = useState(null);
  if (src && src !== failedSrc) {
    return (
      <img
        className="kind-tile thumb"
        src={src}
        alt=""
        title={entry.kind}
        loading="lazy"
        onError={() => setFailedSrc(src)}
      />
    );
  }
  // Also images whose file isn't here (cloud only) or can't be shown.
  return (
    <div className={`kind-tile kind-${entry.kind}`} title={entry.kind}>
      <Icon name={KIND_ICONS[entry.kind] ?? "unknown"} size={iconSize} />
    </div>
  );
}

export function Preview({ entry }) {
  const text = entry.text_content ?? entry.preview_text ?? "";
  switch (entry.kind) {
    case "color": {
      const hex = entry.preview_text ?? "";
      const original = entry.text_content?.trim();
      return (
        <div className="preview preview-color">
          <span className="swatch" style={{ background: hex }} />
          <code>{hex}</code>
          {original && original.toLowerCase() !== hex.toLowerCase() && (
            <span className="muted">{original}</span>
          )}
        </div>
      );
    }
    case "image":
      return (
        <div className="preview-lines">
          <span className="strong">{entry.file_name ?? "Image"}</span>
          <span className="muted">{entry.mime_type}</span>
        </div>
      );
    case "file":
      return (
        <div className="preview-lines">
          <span className="strong">{entry.file_name ?? entry.preview_text ?? "File"}</span>
          <span className="muted">{entry.mime_type}</span>
        </div>
      );
    case "link":
      return <div className="preview preview-link">{entry.preview_text ?? text}</div>;
    case "unknown":
      return (
        <div className="preview-lines">
          <span className="strong">Unrecognized data</span>
          <span className="muted">{entry.mime_type ?? "unknown format"}</span>
        </div>
      );
    default:
      return <div className="preview preview-text">{text}</div>;
  }
}

function BoardMenu({ boards, entry, onToggle, onNewBoard, onClose }) {
  const ref = useRef(null);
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
    document.addEventListener("mousedown", onDown);
    window.addEventListener("keydown", onKey, true);
    return () => {
      document.removeEventListener("mousedown", onDown);
      window.removeEventListener("keydown", onKey, true);
    };
  }, [onClose]);

  return (
    <div className="menu" role="menu" ref={ref}>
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

export default memo(EntryRow);
