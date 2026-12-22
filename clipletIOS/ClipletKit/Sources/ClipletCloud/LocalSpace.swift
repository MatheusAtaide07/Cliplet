import ClipletKit
import Foundation
import GRDB

/// Local bookkeeping for joining and leaving a space. Everything runs inside the caller's
/// transaction.
enum LocalSpace {
    /// Set in `sync_state` while this database belongs to a space.
    static let spaceKey = "space"

    static func state(_ db: Database, _ key: String) throws -> String? {
        try String.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [key])
    }

    static func setState(_ db: Database, _ key: String, _ value: String) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO sync_state (key, value) VALUES (?, ?)", arguments: [key, value])
    }

    /// Gives this device another id, moving its entries along. A device id is enrolled once: the
    /// cloud never accepts the same id again.
    static func changeDeviceId(_ db: Database, to new: String = UUIDv7.generate()) throws {
        let old = try ClipletDatabase.currentDeviceId(db)
        if old == new { return }
        try db.execute(sql: "UPDATE devices SET is_current = 0 WHERE id = ?", arguments: [old])
        try db.execute(sql: """
            INSERT INTO devices (id, name, platform, is_current)
            SELECT ?, name, platform, 1 FROM devices WHERE id = ?
            ON CONFLICT(id) DO UPDATE SET is_current = 1
            """, arguments: [new, old])
        try db.execute(sql: "UPDATE entries SET device_id = ? WHERE device_id = ?", arguments: [new, old])
        try db.execute(sql: "DELETE FROM devices WHERE id = ?", arguments: [old])
    }

    /// Turns a cloud entry with content here into a plain local one: a new id (the cloud keeps
    /// the old one, maybe as a tombstone) that belongs to this device, so it can be sent again.
    static func detach(_ db: Database, entryId: String) throws {
        let new = UUIDv7.generate()
        try db.execute(sql: "PRAGMA defer_foreign_keys = ON") // until this transaction ends
        try db.execute(sql: """
            UPDATE entries SET id = ?, device_id = (SELECT id FROM devices WHERE is_current = 1),
                   sync_status = 'local_only', dirty = 0, remote_seq = NULL, remote_last_used_at = NULL,
                   sync_error = NULL
             WHERE id = ?
            """, arguments: [new, entryId])
        try db.execute(sql: "UPDATE entry_boards SET entry_id = ? WHERE entry_id = ?", arguments: [new, entryId])
    }

    /// The same for a board, which keeps its entries.
    static func detach(_ db: Database, boardId: String) throws {
        let new = UUIDv7.generate()
        try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
        try db.execute(sql: """
            UPDATE boards SET id = ?, sync_status = 'local_only', dirty = 0, remote_seq = NULL WHERE id = ?
            """, arguments: [new, boardId])
        try db.execute(sql: "UPDATE entry_boards SET board_id = ? WHERE board_id = ?", arguments: [new, boardId])
    }

    /// Leaves the space: what has its content here stays as local entries, previews of entries
    /// that are only in the cloud go away.
    static func leave(_ db: Database) throws {
        try db.execute(sql: """
            DELETE FROM entries WHERE sync_status IN ('remote_only', 'pending_download', 'pending_remote_delete')
            """)
        for id in try String.fetchAll(db, sql: "SELECT id FROM entries WHERE sync_status <> 'local_only'") {
            try detach(db, entryId: id)
        }
        try db.execute(sql: "DELETE FROM boards WHERE sync_status = 'pending_remote_delete'")
        // Board ids stay, so joining the same space again doesn't create every board twice.
        try db.execute(sql: "UPDATE boards SET sync_status = 'local_only', dirty = 0, remote_seq = NULL")
        try changeDeviceId(db)
        try db.execute(sql: "UPDATE entries SET device_id = (SELECT id FROM devices WHERE is_current = 1)")
        try db.execute(sql: "DELETE FROM devices WHERE is_current = 0")
        try db.execute(sql: "DELETE FROM sync_state")
        try ClipletDatabase.setSetting(db, "auto_upload", "0")
    }
}
