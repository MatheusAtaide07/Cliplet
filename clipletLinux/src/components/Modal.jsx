import { useEffect, useRef } from "react";
import { Icon } from "../icons";

/** Centered dialog over a dimmed backdrop. Escape or a click on the backdrop closes it. */
export default function Modal({ title, onClose, children, footer, width = 440, focusField = true }) {
  const panel = useRef(null);

  // Parents pass a new `onClose` on every render, and the app re-renders every 2 s while it
  // polls the database. The effects below read it through this ref so they run once per
  // opening; otherwise the focus call would pull focus back to the first field (or the
  // dialog) mid-typing.
  const onCloseRef = useRef(onClose);
  useEffect(() => {
    onCloseRef.current = onClose;
  });

  // Focus the first field, or the dialog itself, once when the dialog opens.
  const focusFieldOnOpen = useRef(focusField);
  useEffect(() => {
    const first = focusFieldOnOpen.current
      ? panel.current?.querySelector("input, select, textarea")
      : null;
    (first ?? panel.current)?.focus();
  }, []);

  useEffect(() => {
    const onKey = (e) => {
      // While a shortcut is being recorded, Escape only cancels that.
      // With one dialog over another, only the top one closes.
      if ([...document.querySelectorAll(".modal")].at(-1) !== panel.current) return;
      if (e.key === "Escape" && !e.target.closest?.("[data-recording]")) {
        e.stopPropagation();
        onCloseRef.current();
      }
    };
    window.addEventListener("keydown", onKey, true);
    return () => window.removeEventListener("keydown", onKey, true);
  }, []);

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
