import { forwardRef } from "react";
import { DATE_FILTERS, KINDS, platformLabel } from "../format";
import { Icon } from "../icons";

/**
 * Search box plus the type, date and device filters (linuxre.md, "Filtros de busca").
 * `action` goes next to the search box, `children` between it and the filters.
 */
const FilterBar = forwardRef(function FilterBar(
  { text, onText, kind, onKind, dateId, onDate, deviceId, onDevice, devices, onClear, action, children },
  searchRef,
) {
  const anyFilter = text || kind || dateId || deviceId;
  return (
    <div className="filters">
      <div className="search-row">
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
          {text && (
            <button className="icon-btn search-clear" onClick={() => onText("")} aria-label="Clear search">
              <Icon name="x" size={16} />
            </button>
          )}
        </div>
        {action}
      </div>

      {children}

      <div className="chip-row filter-row">
        <Select label="Type" value={kind} onChange={onKind}>
          <option value="">All types</option>
          {KINDS.map((k) => (
            <option key={k.id} value={k.id}>
              {k.label}
            </option>
          ))}
        </Select>
        <Select label="Date" value={dateId} onChange={onDate}>
          <option value="">Any time</option>
          {DATE_FILTERS.map((d) => (
            <option key={d.id} value={d.id}>
              {d.label}
            </option>
          ))}
        </Select>
        <Select label="Device" value={deviceId} onChange={onDevice}>
          <option value="">All devices</option>
          {devices.map((d) => (
            <option key={d.id} value={d.id}>
              {platformLabel(d.platform)} - {d.name}
              {d.is_current ? " (this device)" : ""}
            </option>
          ))}
        </Select>
        {anyFilter && (
          <button className="link-btn" onClick={onClear}>
            Clear
          </button>
        )}
      </div>
    </div>
  );
});

function Select({ label, value, onChange, children }) {
  return (
    <label className={`select${value ? " active" : ""}`}>
      <select value={value} onChange={(e) => onChange(e.target.value)} aria-label={label}>
        {children}
      </select>
      <Icon name="chevron" size={14} className="select-caret" />
    </label>
  );
}

export default FilterBar;
