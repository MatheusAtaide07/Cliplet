import { useState } from "react";
import { Icon } from "../icons";

/**
 * A settings section that its heading opens and closes. Open at first; the choice is kept on this
 * computer. The content stays mounted while closed, so what was typed in it isn't lost.
 */
export default function CollapsibleSetting({ id, title, children }) {
  const storageKey = `cliplet-setting-${id}`;
  const [open, setOpen] = useState(() => {
    try {
      return localStorage.getItem(storageKey) !== "closed";
    } catch {
      return true;
    }
  });

  const toggle = () => {
    setOpen(!open);
    try {
      localStorage.setItem(storageKey, open ? "closed" : "open");
    } catch {
      // Storage unavailable: the choice lasts until Settings closes.
    }
  };

  return (
    <section className="setting">
      <h3>
        <button
          className="setting-toggle"
          aria-expanded={open}
          aria-controls={`setting-${id}`}
          onClick={toggle}
        >
          {title}
          <Icon name="chevron" size={16} />
        </button>
      </h3>
      <div className="setting-body" id={`setting-${id}`} hidden={!open}>
        {children}
      </div>
    </section>
  );
}
