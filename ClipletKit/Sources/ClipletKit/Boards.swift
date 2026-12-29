import Foundation
import GRDB

/// A named, colored group of entries.
public struct Board: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    /// `#RRGGBB`.
    public let color: String
    public let entryCount: Int
}

public enum BoardError: LocalizedError, Equatable {
    case emptyName
    case nameTooLong
    case nameTaken(String)
    case badColor
    case notFound

    public var errorDescription: String? {
        switch self {
        case .emptyName: "The board needs a name."
        case .nameTooLong: "Board names are limited to \(Boards.maxNameLength) characters."
        case .nameTaken(let name): "There is already a board named “\(name)”."
        case .badColor: "The board color must look like #RRGGBB."
        case .notFound: "This board no longer exists."
        }
    }
}

/// Boards: an entry can be in several, and deleting a board keeps its entries in the history.
/// Mirrors clipletLinux/crates/core/src/boards.rs; the schema's triggers queue board changes
/// for upload when they concern entries that are in the cloud.
public enum Boards {
    public static let maxNameLength = 40

    /// The same palette as the Linux app.
    public static let colors = ["#EF4444", "#F97316", "#EAB308", "#22C55E",
                                "#14B8A6", "#3B82F6", "#8B5CF6", "#EC4899"]

    /// All boards in display order, without the ones waiting to be deleted in the cloud.
    public static func list(_ db: Database) throws -> [Board] {
        try Row.fetchAll(db, sql: """
            SELECT b.id, b.name, b.color,
                   (SELECT count(*) FROM entry_boards eb WHERE eb.board_id = b.id) AS entry_count
              FROM boards b
             WHERE b.sync_status <> 'pending_remote_delete'
             ORDER BY b.position, b.created_at
            """)
            .map { Board(id: $0["id"], name: $0["name"], color: $0["color"], entryCount: $0["entry_count"]) }
    }

    /// Creates a board at the end of the list and returns its id.
    @discardableResult
    public static func create(_ db: Database, name: String, color: String, nowMs: Int64) throws -> String {
        let name = try clean(name: name)
        try checkFree(db, name: name)
        let id = UUIDv7.generate()
        try db.execute(sql: """
            INSERT INTO boards (id, name, color, position, created_at, updated_at)
            VALUES (?, ?, ?, (SELECT coalesce(max(position), 0) + 1 FROM boards), ?, ?)
            """, arguments: [id, name, try clean(color: color), nowMs, nowMs])
        return id
    }

    /// Renames and/or recolors a board.
    public static func update(_ db: Database, id: String, name: String, color: String, nowMs: Int64) throws {
        let name = try clean(name: name)
        try checkFree(db, name: name, for: id)
        try db.execute(sql: """
            UPDATE boards SET name = ?, color = ?, updated_at = ?
             WHERE id = ? AND sync_status <> 'pending_remote_delete'
            """, arguments: [name, try clean(color: color), nowMs, id])
        if db.changesCount == 0 { throw BoardError.notFound }
    }

    /// Deletes a board; its entries stay in the history. A board that is in the cloud is hidden
    /// and kept until the sync has deleted it there; its links go now, which flags the cloud
    /// entries in it to upload their new board list. If the sync is uploading a board for the
    /// first time at this moment, it sees the row is gone and deletes the cloud copy.
    public static func delete(_ db: Database, id: String) throws {
        try db.execute(sql: """
            UPDATE boards SET sync_status = 'pending_remote_delete', dirty = 0
             WHERE id = ? AND sync_status = 'synced'
            """, arguments: [id])
        if db.changesCount > 0 {
            try db.execute(sql: "DELETE FROM entry_boards WHERE board_id = ?", arguments: [id])
        } else {
            try db.execute(sql: "DELETE FROM boards WHERE id = ? AND sync_status <> 'pending_remote_delete'",
                           arguments: [id])
        }
    }

    /// Puts an entry in a board or takes it out (no-op if it already is as asked).
    public static func set(_ db: Database, entryId: String, boardId: String, member: Bool, nowMs: Int64) throws {
        if member {
            try db.execute(sql: "INSERT OR IGNORE INTO entry_boards (entry_id, board_id, added_at) VALUES (?, ?, ?)",
                           arguments: [entryId, boardId, nowMs])
        } else {
            try db.execute(sql: "DELETE FROM entry_boards WHERE entry_id = ? AND board_id = ?",
                           arguments: [entryId, boardId])
        }
    }

    /// No two boards may have the same name, whatever the case. `id`: the board that gets the name.
    /// It may keep the one it has: two devices can each create a "Work" before they sync.
    private static func checkFree(_ db: Database, name: String, for id: String? = nil) throws {
        let boards = try list(db)
        if let id, boards.contains(where: { $0.id == id && $0.name == name }) { return }
        if let other = boards.first(where: { $0.id != id && $0.name.lowercased() == name.lowercased() }) {
            throw BoardError.nameTaken(other.name)
        }
    }

    static func clean(name: String) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { throw BoardError.emptyName }
        if name.unicodeScalars.count > maxNameLength { throw BoardError.nameTooLong } // like Rust's chars()
        return name
    }

    /// Accepts `#RRGGBB` (any case) and returns it uppercased.
    static func clean(color: String) throws -> String {
        let c = color.trimmingCharacters(in: .whitespaces)
        guard c.utf8.count == 7, c.first == "#",
              c.utf8.dropFirst().allSatisfy({ Character(UnicodeScalar($0)).isHexDigit })
        else { throw BoardError.badColor }
        return c.uppercased()
    }
}

extension Store {
    public func boards() throws -> [Board] {
        try writer.read { try Boards.list($0) }
    }

    @discardableResult
    public func createBoard(name: String, color: String) throws -> String {
        try writer.write { try Boards.create($0, name: name, color: color, nowMs: nowMs()) }
    }

    public func updateBoard(id: String, name: String, color: String) throws {
        try writer.write { try Boards.update($0, id: id, name: name, color: color, nowMs: nowMs()) }
    }

    public func deleteBoard(id: String) throws {
        try writer.write { try Boards.delete($0, id: id) }
    }

    public func setBoard(_ boardId: String, member: Bool, entryId: String) throws {
        try writer.write { try Boards.set($0, entryId: entryId, boardId: boardId, member: member, nowMs: nowMs()) }
    }
}
