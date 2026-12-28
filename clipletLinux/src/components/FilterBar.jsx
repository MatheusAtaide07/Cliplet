import { forwardRef } from "react";
import { DATE_FILTERS, KINDS, platformLabel } from "../format";
import { Icon } from "../icons";

/**
 * Search box plus the type, date and device filters (linuxre.md, "Filtros de busca").
 * `children` goes between the two.
 */
const FilterBar = forwardRef(function FilterBar(
  { text, onText, kind, onKind, dateId, onDate, deviceId, onDevice, devices, onClear, children },
  searchRef,
) {
  const anyFilter = text || kind || dateId || deviceId;
  return (
    <div className="filters">
      <div className="search">
        <Icon name="search" className="search-icon" />
        <input
          ref={searchRef}
          type="search"
          placeholder="Search text, links and file names"
          value={text}
          onChange={(e) => onText(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === "Escape" && text) {
              e.stopPropagation();
              onText("");
            }
          }}
          aria-label="Search the clipboard history"
          spellCheck={false}
        />
        {text ? (
          <button className="icon-btn search-clear" onClick={() => onText("")} aria-label="Clear search">
            <Icon name="x" size={16} />
          </button>
        ) : (
          <kbd className="search-kbd">Ctrl F</kbd>
        )}
      </div>

      {children}

      <div className="chip-row" role="group" aria-label="Type">
        <Chip active={!kind} onClick={() => onKind("")}>
          All types
        </Chip>
        {KINDS.map((k) => (
          <Chip key={k.id} active={kind === k.id} onClick={() => onKind(kind === k.id ? "" : k.id)}>
            <Icon name={k.id} size={14} />
            {k.label}
          </Chip>
        ))}
      </div>

      <div className="chip-row" role="group" aria-label="Date">
        <Chip active={!dateId} onClick={() => onDate("")}>
          Any time
        </Chip>
        {DATE_FILTERS.map((d) => (
          <Chip key={d.id} active={dateId === d.id} onClick={() => onDate(dateId === d.id ? "" : d.id)}>
            {d.label}
          </Chip>
        ))}
        <span className="chip-spacer" />
        <label className={`select${deviceId ? " active" : ""}`}>
          <Icon name="device" size={14} />
          <select value={deviceId} onChange={(e) => onDevice(e.target.value)} aria-label="Device">
            <option value="">All devices</option>
            {devices.map((d) => (
              <option key={d.id} value={d.id}>
                {platformLabel(d.platform)} - {d.name}
                {d.is_current ? " (this device)" : ""}
              </option>
            ))}
          </select>
          <Icon name="chevron" size={14} className="select-caret" />
        </label>
        {anyFilter && (
          <button className="link-btn" onClick={onClear}>
            Clear filters
          </button>
        )}
      </div>
    </div>
  );
});

function Chip({ active, onClick, children }) {
  return (
    <button className={`chip${active ? " active" : ""}`} aria-pressed={active} onClick={onClick}>
      {children}
    </button>
  );
}

export default FilterBar;
