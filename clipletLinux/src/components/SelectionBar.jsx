import { Icon } from "../icons";

const TEXT_KINDS = ["text", "link", "color"];

/** Bottom bar of selection mode: how many entries are picked, and what to do with them. */
export default function SelectionBar({ picks, hiddenCount, armedDelete, onCopy, onDelete, onCancel }) {
  const count = picks.length;
  const texts = picks.filter((e) => TEXT_KINDS.includes(e.kind)).length;
  const mixed = texts > 0 && texts < count;
  const rich = mixed && picks.some((e) => e.kind === "image");
  let hint = "";
  if (!count) hint = "Click entries to select them";
  else if (hiddenCount) hint = `${hiddenCount} not in this view`;
  else if (mixed) hint = rich ? "Together only in rich text apps" : "Pastes as text or as files";

  return (
    <footer className="selection-bar">
      <button className="icon-btn" onClick={onCancel} title="Cancel (Esc)" aria-label="Cancel selection">
        <Icon name="x" />
      </button>
      <div className="selection-text" role="status">
        <span className="strong">{count} selected</span>
        {hint && (
          <span
            className="muted"
            title={
              mixed
                ? `${rich ? "Documents and emails can paste the texts and images together. " : ""}Plain text editors paste only the texts; file managers paste only the files.`
                : undefined
            }
          >
            {hint}
          </span>
        )}
      </div>
      <button
        className={`btn ${armedDelete ? "btn-red" : "btn-ghost"}`}
        onClick={onDelete}
        disabled={!count}
      >
        <Icon name="trash" size={16} />
        {armedDelete ? `Delete ${count}?` : "Delete"}
      </button>
      <button className="btn btn-blue" onClick={onCopy} disabled={!count}>
        <Icon name="copy" size={16} />
        Copy
      </button>
    </footer>
  );
}
