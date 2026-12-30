import { Icon } from "../icons";

/** The full history and the user's boards, as a row of chips. The open board can be edited. */
export default function BoardBar({ boards, boardId, onSelectBoard, onNewBoard, onEditBoard }) {
  return (
    <nav className="chip-row board-bar" aria-label="Boards">
      <button
        className={`chip${boardId === null ? " active" : ""}`}
        aria-pressed={boardId === null}
        onClick={() => onSelectBoard(null)}
      >
        <Icon name="clock" size={14} />
        History
      </button>
      {boards.map((b) => {
        const active = b.id === boardId;
        return (
          <button
            key={b.id}
            className={`chip${active ? " active" : ""}`}
            aria-pressed={active}
            onClick={() => (active ? onEditBoard(b) : onSelectBoard(b.id))}
            title={active ? `Edit ${b.name}` : b.name}
          >
            <span className="dot" style={{ background: b.color }} />
            <span className="chip-label">{b.name}</span>
            {active ? <Icon name="pencil" size={13} /> : <span className="count">{b.entry_count}</span>}
          </button>
        );
      })}
      <button className="chip chip-new" onClick={onNewBoard}>
        <Icon name="plus" size={14} />
        New board
      </button>
    </nav>
  );
}
