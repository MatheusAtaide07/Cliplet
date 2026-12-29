import Foundation
import GRDB

/// `entries.sync_status`: where an entry's content is and what is waiting to happen to it.
public enum SyncStatus: String, Sendable {
    /// Only on this device. Nothing goes to the cloud unless the user sends it.
    case localOnly = "local_only"
    case pendingUpload = "pending_upload"
    case synced
    /// In the cloud: this device has the preview but not the content.
    case remoteOnly = "remote_only"
    case pendingDownload = "pending_download"
    case pendingRemoteDelete = "pending_remote_delete"
}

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
    public let syncStatus: SyncStatus
    public let syncError: String?
    /// A small image that came with a cloud entry, only when there is no file to show.
    public let thumbnail: Data?
    public let boardIds: [String]

    public var lastUsed: Date { Date(timeIntervalSince1970: Double(lastUsedAt) / 1000) }

    /// Whether the content has to be downloaded before it can be copied.
    public var needsDownload: Bool { syncStatus == .remoteOnly || syncStatus == .pendingDownload }

    init(row: Row) {
        id = row["id"]
        kind = Kind(rawValue: row["kind"]) ?? .unknown
        source = row["source"]
        previewText = row["preview_text"]
        filePath = row["file_path"]
        fileName = row["file_name"]
        mimeType = row["mime_type"]
        byteSize = row["byte_size"]
        lastUsedAt = row["last_used_at"]
        deviceName = row["device_name"]
        fromThisDevice = (row["is_current"] as Int?) == 1
        syncStatus = SyncStatus(rawValue: row["sync_status"]) ?? .localOnly
        syncError = row["sync_error"]
        thumbnail = row["thumbnail"]
        boardIds = (row["board_ids"] as String?)?.split(separator: ",").map(String.init) ?? []
    }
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
    /// The most recently used entries first.
    public static func listRecent(_ db: Database, limit: Int = 500) throws -> [EntrySummary] {
        try search(db, SearchQuery(), limit: limit)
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
    ///
    /// An entry that is in the cloud is by default only deleted here, and remembered so the next
    /// sync doesn't bring it back. With `everywhere` (what Linux always does), it is emptied and
    /// hidden right away, and the next sync deletes it in the cloud and so on the other devices.
    /// An entry still waiting for its first upload is just deleted: if the sync was uploading it
    /// at that moment, it sees the row is gone and deletes the cloud copy.
    @discardableResult
    public static func delete(_ writer: any DatabaseWriter, dataDir: URL, id: String,
                              everywhere: Bool = false) throws -> Bool {
        let deleted = try writer.write { db -> (found: Bool, file: String?) in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT sync_status, file_path FROM entries WHERE id = ?", arguments: [id])
            else { return (false, nil) }
            let status = SyncStatus(rawValue: row["sync_status"]) ?? .localOnly
            if status == .pendingRemoteDelete { return (false, nil) }
            let inCloud = status != .localOnly && status != .pendingUpload
            if inCloud && everywhere {
                // Status first: the board-link triggers only flag cloud entries as dirty.
                try db.execute(sql: """
                    UPDATE entries SET sync_status = 'pending_remote_delete', text_content = NULL,
                           file_path = NULL, thumbnail = NULL, dirty = 0, sync_error = NULL
                     WHERE id = ?
                    """, arguments: [id])
                try db.execute(sql: "DELETE FROM entry_boards WHERE entry_id = ?", arguments: [id])
            } else {
                try db.execute(sql: "DELETE FROM entries WHERE id = ?", arguments: [id])
                if inCloud { try HiddenEntries.hide(db, id: id, .deleted) }
            }
            return (true, row["file_path"])
        }
        if let rel = deleted.file { removeMedia(dataDir: dataDir, rel: rel) }
        return deleted.found
    }

    /// Marks a local entry to be uploaded. The schema's trigger queues its boards too. Returns
    /// false when it doesn't exist or is already queued or in the cloud.
    @discardableResult
    public static func queueUpload(_ db: Database, id: String) throws -> Bool {
        try db.execute(sql: """
            UPDATE entries SET sync_status = 'pending_upload', sync_error = NULL
             WHERE id = ? AND sync_status = 'local_only'
            """, arguments: [id])
        return db.changesCount > 0
    }

    /// Marks an entry whose content is only in the cloud to be downloaded.
    @discardableResult
    public static func queueDownload(_ db: Database, id: String) throws -> Bool {
        try db.execute(sql: """
            UPDATE entries SET sync_status = 'pending_download', sync_error = NULL
             WHERE id = ? AND sync_status IN ('remote_only', 'pending_download')
            """, arguments: [id])
        return db.changesCount > 0
    }

    /// Removes `dataDir/rel`, but only if `rel` is a plain relative path inside `media/`.
    public static func removeMedia(dataDir: URL, rel: String) {
        guard let url = Paths.mediaURL(rel, in: dataDir) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

/// Cloud entries this device no longer keeps. They stay in the cloud, so without a note the next
/// sync would add them again. Stored in `sync_state` (`hidden:<entry id>`), which only the sync
/// code reads, so the schema stays the same as on Linux.
public enum HiddenEntries {
    public enum Reason: Equatable, Sendable {
        /// The user deleted it from this device.
        case deleted
        /// Local retention removed it when it was last used at this time (epoch ms). It comes
        /// back if another device uses it again.
        case expired(lastUsedAt: Int64)
    }

    static let prefix = "hidden:"

    public static func hide(_ db: Database, id: String, _ reason: Reason) throws {
        let value = switch reason {
        case .deleted: "deleted"
        case .expired(let ms): "expired:\(ms)"
        }
        try db.execute(sql: "INSERT OR REPLACE INTO sync_state (key, value) VALUES (?, ?)",
                       arguments: [prefix + id, value])
    }

    public static func reason(_ db: Database, id: String) throws -> Reason? {
        guard let value = try String.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = ?",
                                              arguments: [prefix + id]) else { return nil }
        if value.hasPrefix("expired:"), let ms = Int64(value.dropFirst(8)) { return .expired(lastUsedAt: ms) }
        return .deleted
    }

    public static func unhide(_ db: Database, id: String) throws {
        try db.execute(sql: "DELETE FROM sync_state WHERE key = ?", arguments: [prefix + id])
    }
}

/// Automatic history cleanup: entries not used for `settings.retention_days` days are deleted,
/// with their media file. For entries in the cloud this only removes the copy here, never the one
/// in the cloud. (clipletLinux/crates/core/src/retention.rs keeps those; a phone has less room.)
public enum Retention {
    public static let defaultDays: Int64 = 30
    /// What the user can pick, in days, the same as on Linux. 0 = never delete.
    public static let options = [7, 15, 30, 0]
    static let dayMs: Int64 = 24 * 60 * 60 * 1000

    /// Entries last used before the first argument. The second: whether the ones in a board are kept.
    private static let expired = """
        last_used_at < ?
           AND sync_status IN ('local_only', 'synced', 'remote_only') AND dirty = 0
           AND (? = 0 OR NOT EXISTS
                  (SELECT 1 FROM entry_boards eb WHERE eb.entry_id = entries.id))
        """

    private static func keepsBoards(_ db: Database) throws -> Bool {
        try ClipletDatabase.settingInt(db, "keep_board_entries", default: 1) != 0
    }

    /// How many entries `purgeExpired` would delete if the setting were `days`.
    public static func expiredCount(_ db: Database, days: Int, nowMs: Int64) throws -> Int {
        guard days > 0 else { return 0 }
        return try Int.fetchOne(db, sql: "SELECT count(*) FROM entries WHERE \(expired)",
                                arguments: [nowMs - Int64(days) * dayMs, keepsBoards(db) ? 1 : 0]) ?? 0
    }

    /// Deletes every entry whose `last_used_at` is more than `retention_days` before `now`,
    /// except those with something still to upload or download. Entries in a board are kept
    /// while `keep_board_entries` is 1. Rows go first, files after the commit. Returns how many
    /// entries were deleted.
    @discardableResult
    public static func purgeExpired(_ writer: any DatabaseWriter, dataDir: URL, nowMs: Int64) throws -> Int {
        let files = try writer.writeWithoutTransaction { db -> [String?] in
            var files: [String?] = []
            try db.inTransaction(.immediate) {
                let days = try ClipletDatabase.settingInt(db, "retention_days", default: defaultDays)
                guard days > 0 else { return .commit }
                let cutoff = nowMs - days * dayMs
                let rows = try Row.fetchAll(db, sql: """
                    DELETE FROM entries WHERE \(expired)
                    RETURNING id, sync_status, last_used_at, file_path
                    """, arguments: [cutoff, keepsBoards(db) ? 1 : 0])
                for row in rows where (row["sync_status"] as String) != SyncStatus.localOnly.rawValue {
                    try HiddenEntries.hide(db, id: row["id"], .expired(lastUsedAt: row["last_used_at"]))
                }
                files = rows.map { $0["file_path"] }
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

    /// All the text of a text, link or color entry, or about its first `maxBytes` if it is so big that
    /// it is in a file. Nil for the other kinds, and when the content is only in the cloud.
    public func fullText(id: String, maxBytes: Int = .max) throws -> String? {
        guard let source = try clipSource(id: id), [.text, .link, .color].contains(source.kind) else { return nil }
        if let text = source.textContent { return text }
        guard let url = source.filePath.flatMap(mediaURL) else { return nil }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return String(decoding: try file.read(upToCount: maxBytes) ?? Data(), as: UTF8.self)
    }

    /// The entries were copied again: move them to the top, the first one first.
    public func touch(ids: [String]) throws {
        try writer.write { db in
            let now = nowMs()
            for (index, id) in ids.reversed().enumerated() {
                try ClipletDatabase.touch(db, id: id, nowMs: now + Int64(index))
            }
        }
    }

    public func search(_ query: SearchQuery, limit: Int = 500) throws -> [EntrySummary] {
        try writer.read { try Entries.search($0, query, limit: limit) }
    }

    public func entry(id: String) throws -> EntrySummary? {
        try writer.read { try Entries.find($0, id: id) }
    }

    public func devices() throws -> [Device] {
        try writer.read { try Entries.devices($0) }
    }

    @discardableResult
    public func delete(id: String, everywhere: Bool = false) throws -> Bool {
        try Entries.delete(writer, dataDir: dataDir, id: id, everywhere: everywhere)
    }

    @discardableResult
    public func queueUpload(id: String) throws -> Bool {
        try writer.write { try Entries.queueUpload($0, id: id) }
    }

    @discardableResult
    public func queueDownload(id: String) throws -> Bool {
        try writer.write { try Entries.queueDownload($0, id: id) }
    }

    /// Whether new entries are sent to the cloud by themselves (`settings.auto_upload`).
    public func autoUpload() throws -> Bool {
        try writer.read { try ClipletDatabase.settingInt($0, "auto_upload", default: 0) } != 0
    }

    public func setAutoUpload(_ on: Bool) throws {
        try writer.write { try ClipletDatabase.setSetting($0, "auto_upload", on ? "1" : "0") }
    }

    /// After how many days without use an entry is deleted (`settings.retention_days`). 0 = never.
    public func retentionDays() throws -> Int {
        Int(try writer.read { try ClipletDatabase.settingInt($0, "retention_days", default: Retention.defaultDays) })
    }

    public func setRetentionDays(_ days: Int) throws {
        try writer.write { try ClipletDatabase.setSetting($0, "retention_days", String(days)) }
    }

    public func expiredCount(days: Int) throws -> Int {
        try writer.read { try Retention.expiredCount($0, days: days, nowMs: nowMs()) }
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
