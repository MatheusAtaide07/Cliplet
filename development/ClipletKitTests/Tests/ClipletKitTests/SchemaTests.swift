import GRDB
import XCTest
@testable import ClipletKit

final class SchemaTests: XCTestCase {
    /// The bundled schema.sql must stay byte-identical to the Linux one, so both apps read and
    /// write the same database layout. Only reads clipletLinux; skipped outside the monorepo.
    func testSchemaMatchesLinux() throws {
        let development = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // ClipletKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // ClipletKitTests
            .deletingLastPathComponent() // development
        let linux = development.deletingLastPathComponent()
            .appendingPathComponent("clipletLinux/crates/core/schema.sql")
        guard FileManager.default.fileExists(atPath: linux.path) else {
            throw XCTSkip("clipletLinux is not next to development")
        }
        XCTAssertEqual(try ClipletDatabase.schemaSQL(), try String(contentsOf: linux, encoding: .utf8),
                       "Copy clipletLinux/crates/core/schema.sql into ClipletKit/Sources/ClipletKit/Resources/")
    }

    func testMigrationIsIdempotentAndVersioned() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cliplet-schema-\(UUIDv7.generate())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("cliplet.db")

        do {
            let pool = try ClipletDatabase.open(at: url)
            try pool.write { try $0.execute(sql: "INSERT INTO settings (key, value) VALUES ('probe', 'kept')") }
        }
        let pool = try ClipletDatabase.open(at: url) // second open must not re-run the DDL
        try pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA user_version"), ClipletDatabase.schemaVersion)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key = 'probe'"), "kept")
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA journal_mode"), "wal")
            XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA foreign_keys"), 1)
            XCTAssertEqual(try ClipletDatabase.settingInt(db, "retention_days", default: 0), 30)
            XCTAssertEqual(try ClipletDatabase.settingInt(db, "auto_upload", default: 1), 0)
        }
    }

    func testFullTextSearchWorks() throws {
        let db = try ClipletDatabase.openInMemory()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cliplet-fts-\(UUIDv7.generate())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try Store(writer: db, dataDir: dir, device: DeviceInfo(name: "iPad", platform: "ipados"))
        _ = try store.ingest(XCTUnwrap(store.textItem("Ação rápida no iPhone")), source: .shareSheet)
        let hits = try db.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM entries_fts WHERE entries_fts MATCH 'acao'")
        }
        XCTAssertEqual(hits, 1) // remove_diacritics 2, like on Linux
    }

    func testSchemaRejectsUnknownKindAndSource() throws {
        let db = try ClipletDatabase.openInMemory()
        try db.write { db in
            let device = try ClipletDatabase.currentDevice(db, DeviceInfo(name: "x", platform: "ios"))
            XCTAssertThrowsError(try db.execute(sql: """
                INSERT INTO entries (id, device_id, kind, created_at, last_used_at, content_hash)
                VALUES ('a', ?, 'video', 0, 0, 'h')
                """, arguments: [device]))
            XCTAssertThrowsError(try db.execute(sql: """
                INSERT INTO entries (id, device_id, kind, source, created_at, last_used_at, content_hash)
                VALUES ('b', ?, 'text', 'airdrop', 0, 0, 'h')
                """, arguments: [device]))
        }
    }
}
