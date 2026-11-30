import { Icon } from "../icons";

/** Left column: the full history, the user's boards, and settings. */
export default function Sidebar({
  boards,
  boardId,
  onSelectBoard,
  onNewBoard,
  onEditBoard,
  onOpenSettings,
  historyCount,
}) {
  return (
    <aside className="sidebar">
      <div className="brand">
        <span className="brand-mark" aria-hidden="true">
          <Icon name="layers" size={16} />
        </span>
        Cliplet
      </div>

      <nav className="nav">
        <button
          className={`nav-item${boardId === null ? " active" : ""}`}
          onClick={() => onSelectBoard(null)}
        >
          <Icon name="clock" />
          <span className="nav-label">History</span>
          {historyCount != null && <span className="count">{historyCount}</span>}
        </button>
      </nav>

      <div className="section-head">Boards</div>
      <ul className="board-list">
        {boards.map((b) => (
          <li key={b.id} className={boardId === b.id ? "active" : ""}>
            <button className="nav-item" onClick={() => onSelectBoard(b.id)}>
              <span className="dot" style={{ background: b.color }} />
              <span className="nav-label">{b.name}</span>
              <span className="count">{b.entry_count}</span>
            </button>
            <button
              className="icon-btn board-edit"
              onClick={() => onEditBoard(b)}
              title={`Edit ${b.name}`}
              aria-label={`Edit board ${b.name}`}
            >
              <Icon name="pencil" size={15} />
            </button>
          </li>
        ))}
      </ul>
      {boards.length === 0 && (
        <p className="sidebar-hint">Keep the entries you reuse in named, colored boards.</p>
      )}
      <button className="btn btn-green btn-block" onClick={onNewBoard}>
        <Icon name="plus" />
        New board
      </button>

      <div className="sidebar-foot">
        <button className="nav-item" onClick={onOpenSettings}>
          <Icon name="sliders" />
          <span className="nav-label">Settings</span>
        </button>
      </div>
    </aside>
  );
}
