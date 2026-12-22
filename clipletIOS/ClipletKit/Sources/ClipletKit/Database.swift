import Foundation
import GRDB
#if canImport(UIKit)
import UIKit
#endif

/// This install of the app, as stored in `devices`.
public struct DeviceInfo: Sendable, Equatable {
    public var name: String
    /// `ios` or `ipados` (the schema also allows `macos` and `linux`).
    public var platform: String

    public init(name: String, platform: String) {
        self.name = name
        self.platform = platform
    }
}

#if canImport(UIKit)
extension DeviceInfo {
    /// The device the app runs on: `ipados` on iPad, `ios` otherwise.
    @MainActor
    public static var current: DeviceInfo {
        let device = UIDevice.current
        return DeviceInfo(name: device.name,
                          platform: device.userInterfaceIdiom == .pad ? "ipados" : "ios")
    }
}
#endif

/// The local SQLite store. The schema is `Resources/schema.sql`, an exact copy of
/// clipletLinux/crates/core/schema.sql, and it is opened the same way as
/// clipletLinux/crates/core/src/db.rs: WAL, foreign keys, a 5 s busy timeout, and the schema
/// created once under `PRAGMA user_version`.
public enum ClipletDatabase {
    /// Same value as `SCHEMA_VERSION` in db.rs.
    public static let schemaVersion = 1

    /// Opens (and creates, the first time) the database in WAL mode.
    ///
    /// The app keeps its pool open while running, so it passes `observesSuspension: true` and
    /// posts `Database.suspendNotification` when it goes to the background: iOS kills a
    /// suspended process that holds a SQLite lock on a file in a shared App Group container
    /// (0xdead10cc). The extension opens the pool, writes and lets it go before it finishes.
    public static func open(at url: URL, observesSuspension: Bool = false) throws -> DatabasePool {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let pool = try DatabasePool(path: url.path, configuration: configuration(observesSuspension))
        try migrate(pool)
        return pool
    }

    /// In-memory database with the schema, for tests.
    public static func openInMemory() throws -> DatabaseQueue {
        let queue = try DatabaseQueue(configuration: configuration(false))
        try migrate(queue)
        return queue
    }

    static func configuration(_ observesSuspension: Bool) -> Configuration {
        var config = Configuration()
        config.foreignKeysEnabled = true // per connection; both apps' connections must enable it
        config.busyMode = .timeout(5)
        config.observesSuspensionNotifications = observesSuspension
        return config
    }

    /// The bundled schema.sql.
    public static func schemaSQL() throws -> String {
        guard let url = Bundle.module.url(forResource: "schema", withExtension: "sql") else {
            throw ClipletError.schemaMissing
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Creates the schema when `user_version` is below `schemaVersion`. Checked inside an
    /// IMMEDIATE transaction, so the app and the extension can't both create it.
    public static func migrate(_ writer: any DatabaseWriter) throws {
        // The PRAGMAs at the top of schema.sql are per connection and can't run inside a
        // transaction; the configuration already applies them.
        let ddl = try schemaSQL()
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).uppercased().hasPrefix("PRAGMA") }
            .joined(separator: "\n")
        try writer.writeWithoutTransaction { db in
            try db.inTransaction(.immediate) {
                let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
                if version < schemaVersion {
                    try db.execute(sql: ddl)
                    try db.execute(sql: "PRAGMA user_version = \(schemaVersion)")
                }
                return .commit
            }
        }
    }

    // MARK: - Queries shared by the app and the extension (mirror db.rs)

    /// Reads an integer from the `settings` table, with a fallback if missing or not a number.
    public static func settingInt(_ db: Database, _ key: String, default fallback: Int64) throws -> Int64 {
        let value = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key = ?",
                                        arguments: [key])
        return value.flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) } ?? fallback
    }

    public static func setSetting(_ db: Database, _ key: String, _ value: String) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)", arguments: [key, value])
    }

    /// Id of this device (the row with `is_current = 1`), created on first use.
    public static func currentDevice(_ db: Database, _ info: DeviceInfo) throws -> String {
        if let id = try String.fetchOne(db, sql: "SELECT id FROM devices WHERE is_current = 1") {
            return id
        }
        let id = UUIDv7.generate()
        try db.execute(
            sql: "INSERT INTO devices (id, name, platform, is_current) VALUES (?, ?, ?, 1)",
            arguments: [id, info.name, info.platform])
        return id
    }

    /// Id of this device, which `currentDevice` has created.
    public static func currentDeviceId(_ db: Database) throws -> String {
        guard let id = try String.fetchOne(db, sql: "SELECT id FROM devices WHERE is_current = 1") else {
            throw ClipletError.noCurrentDevice
        }
        return id
    }

    /// An entry already in the history.
    public struct Existing: Equatable, Sendable {
        public let id: String
        public let kind: String
    }

    /// The newest entry with this content hash (entries about to be deleted remotely don't count).
    public static func findByHash(_ db: Database, _ hash: String) throws -> Existing? {
        try Row.fetchOne(db, sql: """
            SELECT id, kind FROM entries
             WHERE content_hash = ? AND sync_status <> 'pending_remote_delete'
             ORDER BY last_used_at DESC LIMIT 1
            """, arguments: [hash])
            .map { Existing(id: $0["id"], kind: $0["kind"]) }
    }

    /// Marks an entry as used now: it moves to the top of the history and into the date filters.
    public static func touch(_ db: Database, id: String, nowMs: Int64) throws {
        try db.execute(sql: "UPDATE entries SET last_used_at = max(last_used_at, ?) WHERE id = ?",
                       arguments: [nowMs, id])
    }

    /// Where a capture came from (`entries.source`).
    public enum Source: String, Sendable {
        /// The "Copy to clipboard history" share action.
        case shareSheet = "share_sheet"
        /// The in-app Paste button: content read from the clipboard.
        case clipboard
        case keyboard
        case manual
    }

    /// A new entry. Exactly one of `textContent` / `filePath` is set.
    public struct NewEntry: Sendable {
        public var id: String
        public var deviceId: String
        public var kind: Kind
        public var source: Source
        public var contentHash: String
        public var previewText: String?
        public var textContent: String?
        /// Relative to the data dir, e.g. `media/<id>.png`.
        public var filePath: String?
        public var fileName: String?
        public var mimeType: String?
        public var byteSize: Int64
    }

    /// Inserts a captured entry: `local_only` (nothing goes to the cloud unless the user sends
    /// it), created and last used now.
    public static func insertEntry(_ db: Database, _ e: NewEntry, nowMs: Int64) throws {
        try db.execute(sql: """
            INSERT INTO entries (id, device_id, kind, source, created_at, last_used_at, content_hash,
                                 preview_text, text_content, file_path, file_name, mime_type, byte_size)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [
                e.id, e.deviceId, e.kind.rawValue, e.source.rawValue, nowMs, nowMs, e.contentHash,
                e.previewText, e.textContent, e.filePath, e.fileName, e.mimeType, e.byteSize,
            ])
    }
}
