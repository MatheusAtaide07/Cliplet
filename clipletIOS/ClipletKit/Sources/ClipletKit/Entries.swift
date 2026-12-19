import Foundation
import GRDB

/// One row of the history list.
public struct EntrySummary: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: Kind
    public let source: String
    public let previewText: String?
    /// Relative to the data dir (`media/…`), for images and files.
    public let filePath: String?
    public let fileName: String?
    public let mimeType: String?
    public let byteSize: Int64
    public let lastUsedAt: Int64
    public let deviceName: String?
    public let fromThisDevice: Bool

    public var lastUsed: Date { Date(timeIntervalSince1970: Double(lastUsedAt) / 1000) }
}

/// Where an entry's full content is, to put it back on the clipboard.
public struct ClipSource: Equatable, Sendable {
    public let kind: Kind
    /// Full inline content.
    public let textContent: String?
    /// Relative to the data dir.
    public let filePath: String?
    public let fileName: String?
    public let mimeType: String?
}

/// Actions on history entries. Mirrors clipletLinux/crates/core/src/entries.rs.
public enum Entries {
    /// The most recently used entries first. Entries only in the cloud (no content on this
    /// device yet) and entries being deleted remotely are left out.
    public static func listRecent(_ db: Database, limit: Int = 500) throws -> [EntrySummary] {
        try Row.fetchAll(db, sql: """
            SELECT e.id, e.kind, e.source, e.preview_text, e.file_path, e.file_name, e.mime_type,
                   e.byte_size, e.last_used_at, d.name AS device_name, d.is_current
              FROM entries e
              LEFT JOIN devices d ON d.id = e.device_id
             WHERE e.sync_status NOT IN ('remote_only', 'pending_remote_delete')
             ORDER BY e.last_used_at DESC
             LIMIT ?
            """, arguments: [limit])
            .map { row in
                EntrySummary(
                    id: row["id"],
                    kind: Kind(rawValue: row["kind"]) ?? .unknown,
                    source: row["source"],
                    previewText: row["preview_text"],
                    filePath: row["file_path"],
                    fileName: row["file_name"],
                    mimeType: row["mime_type"],
                    byteSize: row["byte_size"],
                    lastUsedAt: row["last_used_at"],
                    deviceName: row["device_name"],
                    fromThisDevice: (row["is_current"] as Int?) == 1)
            }
    }

    public static func clipSource(_ db: Database, id: String) throws -> ClipSource? {
        try Row.fetchOne(db, sql: """
            SELECT kind, text_content, file_path, file_name, mime_type FROM entries WHERE id = ?
            """, arguments: [id])
            .map { row in
                ClipSource(kind: Kind(rawValue: row["kind"]) ?? .unknown,
                           textContent: row["text_content"],
                           filePath: row["file_path"],
                           fileName: row["file_name"],
                           mimeType: row["mime_type"])
            }
    }

    /// Deletes an entry and its file in `media/`. Returns false if there was no such entry.
    /// The row goes first, so the database never points at a missing file.
    @discardableResult
    public static func delete(_ writer: any DatabaseWriter, dataDir: URL, id: String) throws -> Bool {
        let deleted = try writer.write { db -> (found: Bool, file: String?) in
            guard let row = try Row.fetchOne(
                db, sql: "DELETE FROM entries WHERE id = ? RETURNING file_path", arguments: [id])
            else { return (false, nil) }
            return (true, row["file_path"])
        }
        if let rel = deleted.file { removeMedia(dataDir: dataDir, rel: rel) }
        return deleted.found
    }

    /// Removes `dataDir/rel`, but only if `rel` is a plain relative path inside `media/`.
    static func removeMedia(dataDir: URL, rel: String) {
        guard let url = Paths.mediaURL(rel, in: dataDir) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

/// Automatic history cleanup: entries not used for `settings.retention_days` days are deleted,
/// with their media file. Mirrors clipletLinux/crates/core/src/retention.rs.
public enum Retention {
    public static let defaultDays: Int64 = 30
    static let dayMs: Int64 = 24 * 60 * 60 * 1000

    /// Deletes every `local_only` entry whose `last_used_at` is more than `retention_days`
    /// before `now`. Entries in a board are kept while `keep_board_entries` is 1. Rows go
    /// first, files after the commit. Returns how many entries were deleted.
    @discardableResult
    public static func purgeExpired(_ writer: any DatabaseWriter, dataDir: URL, nowMs: Int64) throws -> Int {
        let files = try writer.writeWithoutTransaction { db -> [String?] in
            var files: [String?] = []
            try db.inTransaction(.immediate) {
                let days = try ClipletDatabase.settingInt(db, "retention_days", default: defaultDays)
                guard days > 0 else { return .commit }
                let cutoff = nowMs - days * dayMs
                let keepBoards = try ClipletDatabase.settingInt(db, "keep_board_entries", default: 1) != 0
                files = try Row.fetchAll(db, sql: """
                    DELETE FROM entries
                     WHERE last_used_at < ?
                       AND sync_status = 'local_only'
                       AND (? = 0 OR NOT EXISTS
                              (SELECT 1 FROM entry_boards eb WHERE eb.entry_id = entries.id))
                    RETURNING file_path
                    """, arguments: [cutoff, keepBoards ? 1 : 0])
                    .map { $0["file_path"] }
                return .commit
            }
            return files
        }
        for rel in files.compactMap({ $0 }) {
            Entries.removeMedia(dataDir: dataDir, rel: rel)
        }
        return files.count
    }
}

// MARK: - App-facing operations on the shared store

extension Store {
    public func recentEntries(limit: Int = 500) throws -> [EntrySummary] {
        try writer.read { try Entries.listRecent($0, limit: limit) }
    }

    public func clipSource(id: String) throws -> ClipSource? {
        try writer.read { try Entries.clipSource($0, id: id) }
    }

    /// The entry was copied again: move it to the top.
    public func touch(id: String) throws {
        try writer.write { try ClipletDatabase.touch($0, id: id, nowMs: nowMs()) }
    }

    @discardableResult
    public func delete(id: String) throws -> Bool {
        try Entries.delete(writer, dataDir: dataDir, id: id)
    }

    @discardableResult
    public func purgeExpired() throws -> Int {
        try Retention.purgeExpired(writer, dataDir: dataDir, nowMs: nowMs())
    }

    /// The file behind an image or file entry.
    public func mediaURL(_ rel: String) -> URL? {
        Paths.mediaURL(rel, in: dataDir)
    }
}

extension ClipletDatabase {
    /// Call when the app goes to the background: pools opened with `observesSuspension`
    /// release their locks, so iOS doesn't kill the suspended app (0xdead10cc).
    public static func suspend() {
        NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
    }

    /// Call when the app is active again.
    public static func resume() {
        NotificationCenter.default.post(name: Database.resumeNotification, object: nil)
    }
}
