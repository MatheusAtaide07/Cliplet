import { useEffect, useRef } from "react";
import { Icon } from "../icons";

/** Centered dialog over a dimmed backdrop. Escape or a click on the backdrop closes it. */
export default function Modal({ title, onClose, children, footer, width = 440, focusField = true }) {
  const panel = useRef(null);

  useEffect(() => {
    const onKey = (e) => {
      if (e.key === "Escape") {
        e.stopPropagation();
        onClose();
      }
    };
    window.addEventListener("keydown", onKey, true);
    // Focus the first field, or the dialog itself.
    const first = focusField ? panel.current?.querySelector("input, select, textarea") : null;
    (first ?? panel.current)?.focus();
    return () => window.removeEventListener("keydown", onKey, true);
  }, [onClose, focusField]);

  return (
    <div className="backdrop" onMouseDown={(e) => e.target === e.currentTarget && onClose()}>
      <div
        className="modal"
        role="dialog"
        aria-modal="true"
        aria-label={title}
        ref={panel}
        tabIndex={-1}
        style={{ width }}
      >
        <header className="modal-head">
          <h2>{title}</h2>
          <button className="icon-btn" onClick={onClose} title="Close" aria-label="Close">
            <Icon name="x" />
          </button>
        </header>
        <div className="modal-body">{children}</div>
        {footer && <footer className="modal-foot">{footer}</footer>}
      </div>
    </div>
  );
}
