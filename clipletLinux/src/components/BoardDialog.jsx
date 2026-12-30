import { useState } from "react";
import { BOARD_COLORS } from "../format";
import { Icon } from "../icons";
import Modal from "./Modal";

/** Create a board (board = null) or edit / delete an existing one. */
export default function BoardDialog({ board, onSave, onDelete, onClose }) {
  const [name, setName] = useState(board?.name ?? "");
  const [color, setColor] = useState(board?.color ?? BOARD_COLORS[5]);
  const [confirmDelete, setConfirmDelete] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");

  const submit = async (e) => {
    e.preventDefault();
    if (!name.trim()) {
      setError("Give the board a name.");
      return;
    }
    if (!/^#[0-9a-f]{6}$/i.test(color)) {
      setError("Write the color as #RRGGBB, for example #3B82F6.");
      return;
    }
    setBusy(true);
    try {
      await onSave(name.trim(), color.toUpperCase());
    } catch (err) {
      setError(String(err));
      setBusy(false);
    }
  };

  const remove = async () => {
    if (!confirmDelete) {
      setConfirmDelete(true);
      return;
    }
    setBusy(true);
    try {
      await onDelete();
    } catch (err) {
      setError(String(err));
      setBusy(false);
    }
  };

  return (
    <Modal
      title={board ? "Edit board" : "New board"}
      onClose={onClose}
      footer={
        <>
          {board && (
            <button className="btn btn-red" onClick={remove} disabled={busy}>
              <Icon name="trash" size={16} />
              {confirmDelete ? "Click again to delete" : "Delete board"}
            </button>
          )}
          <span className="grow" />
          <button className="btn btn-ghost" onClick={onClose} disabled={busy}>
            Cancel
          </button>
          <button className="btn btn-green" type="submit" form="board-form" disabled={busy}>
            <Icon name="check" size={16} />
            {board ? "Save" : "Create board"}
          </button>
        </>
      }
    >
      <form id="board-form" onSubmit={submit} className="form">
        <label className="field">
          <span className="field-label">Name</span>
          <input
            className="input"
            value={name}
            maxLength={40}
            onChange={(e) => {
              setName(e.target.value);
              setError("");
            }}
            placeholder="Work, Design, Snippets..."
          />
        </label>

        <div className="field">
          <span className="field-label">Color</span>
          <div className="swatches" role="radiogroup" aria-label="Board color">
            {BOARD_COLORS.map((c) => (
              <button
                key={c}
                type="button"
                role="radio"
                aria-checked={color.toUpperCase() === c}
                aria-label={c}
                className={`swatch-btn${color.toUpperCase() === c ? " on" : ""}`}
                style={{ "--c": c }}
                onClick={() => setColor(c)}
              />
            ))}
          </div>
          {/* Typed, as the system color picker would open behind the panel. */}
          <input
            className="input"
            value={color}
            maxLength={7}
            onChange={(e) => {
              setColor(e.target.value);
              setError("");
            }}
            aria-label="Color code"
            placeholder="#RRGGBB"
            spellCheck={false}
          />
        </div>

        <div className="field">
          <span className="field-label">Preview</span>
          <div className="board-preview">
            <span className="dot" style={{ background: color }} />
            <span>{name.trim() || "Untitled board"}</span>
            <span className="board-tag" style={{ "--board": color }}>
              {name.trim() || "Untitled board"}
            </span>
          </div>
        </div>

        {board && (
          <p className="hint">Deleting a board keeps its entries in your history.</p>
        )}
        {error && <p className="form-error">{error}</p>}
      </form>
    </Modal>
  );
}
