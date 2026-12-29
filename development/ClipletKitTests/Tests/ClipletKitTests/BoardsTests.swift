import GRDB
import XCTest
@testable import ClipletKit

final class BoardsTests: XCTestCase {
    private var dir: URL!
    private var db: DatabaseQueue!
    private var store: Store!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cliplet-boards-\(UUIDv7.generate())")
        db = try ClipletDatabase.openInMemory()
        store = try Store(writer: db, dataDir: dir, device: DeviceInfo(name: "iPhone", platform: "ios"))
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func add(_ text: String, status: String = "local_only") throws -> String {
        guard case .new(let id, _, _, _) = try store.ingest(XCTUnwrap(store.textItem(text)), source: .clipboard)
        else { throw XCTSkip("duplicate") }
        try db.write { try $0.execute(sql: "UPDATE entries SET sync_status = ? WHERE id = ?", arguments: [status, id]) }
        return id
    }

    private func value<T: DatabaseValueConvertible>(_ sql: String) throws -> T? {
        try db.read { try T.fetchOne($0, sql: sql) }
    }

    func testCreateListUpdateDelete() throws {
        let a = try store.createBoard(name: "  Work  ", color: "#3b82f6")
        let b = try store.createBoard(name: "Design", color: "#EC4899")
        XCTAssertEqual(try store.boards().map(\.name), ["Work", "Design"])
        XCTAssertEqual(try store.boards()[0].color, "#3B82F6")
        try store.updateBoard(id: a, name: "Office", color: "#22C55E")
        XCTAssertEqual(try store.boards()[0].name, "Office")
        try store.deleteBoard(id: a)
        XCTAssertEqual(try store.boards().map(\.id), [b])
        XCTAssertThrowsError(try store.updateBoard(id: a, name: "x", color: "#22C55E"))
    }

    func testValidation() throws {
        XCTAssertThrowsError(try store.createBoard(name: "   ", color: "#FFFFFF"))
        XCTAssertThrowsError(try store.createBoard(name: String(repeating: "x", count: 41), color: "#FFFFFF"))
        for bad in ["red", "#FFF", "#GGGGGG", "FFFFFF", "#FFFFFF00", "#ＦＦＦＦＦＦ"] {
            XCTAssertThrowsError(try store.createBoard(name: "ok", color: bad), bad)
        }
        XCTAssertEqual(try store.boards(), [])
    }

    func testNamesAreUnique() throws {
        let a = try store.createBoard(name: "Reunião", color: "#3B82F6")
        let b = try store.createBoard(name: "Work", color: "#3B82F6")
        XCTAssertThrowsError(try store.createBoard(name: " REUNIÃO ", color: "#22C55E")) {
            XCTAssertEqual($0 as? BoardError, .nameTaken("Reunião"))
        }
        XCTAssertThrowsError(try store.updateBoard(id: b, name: "reunião", color: "#22C55E"))
        XCTAssertEqual(try store.boards().map(\.name), ["Reunião", "Work"])
        try store.updateBoard(id: a, name: "REUNIÃO", color: "#22C55E") // its own

        // Two with the same name, from another device: each can still be edited
        try db.write { try $0.execute(sql: "UPDATE boards SET name = 'Same'") }
        try store.updateBoard(id: a, name: "Same", color: "#EC4899")
        XCTAssertEqual(try store.boards()[0].color, "#EC4899")

        // A name is free again once its board is deleted, also before the cloud knows
        try db.write { try $0.execute(sql: "UPDATE boards SET sync_status = 'synced'") }
        try store.deleteBoard(id: a)
        try store.deleteBoard(id: b)
        XCTAssertNoThrow(try store.createBoard(name: "Same", color: "#3B82F6"))
    }

    func testMembershipAndDeletingKeepsEntries() throws {
        let e = try add("hello")
        let b = try store.createBoard(name: "Work", color: "#3B82F6")
        try store.setBoard(b, member: true, entryId: e)
        try store.setBoard(b, member: true, entryId: e) // already there
        XCTAssertEqual(try store.boards()[0].entryCount, 1)
        try store.setBoard(b, member: false, entryId: e)
        XCTAssertEqual(try store.boards()[0].entryCount, 0)
        try store.setBoard(b, member: true, entryId: e)
        try store.deleteBoard(id: b)
        XCTAssertEqual(try store.recentEntries().map(\.id), [e])
        XCTAssertEqual(try store.recentEntries()[0].boardIds, [])
        XCTAssertThrowsError(try store.setBoard("missing", member: true, entryId: e))
    }

    func testDeletingACloudBoardWaitsForTheServer() throws {
        let e = try add("hello", status: "synced")
        let b = try store.createBoard(name: "Work", color: "#3B82F6")
        try store.setBoard(b, member: true, entryId: e) // the triggers queue both
        XCTAssertEqual(try value("SELECT sync_status FROM boards"), "pending_upload")
        try db.write { try $0.execute(sql: "UPDATE entries SET dirty = 0; UPDATE boards SET sync_status = 'synced'") }
        try store.deleteBoard(id: b)
        XCTAssertEqual(try store.boards(), [])
        XCTAssertEqual(try value("SELECT sync_status FROM boards"), "pending_remote_delete")
        XCTAssertEqual(try value("SELECT dirty FROM entries"), 1) // its new board list goes up
    }

    func testDeletingCloudEntries() throws {
        // Only here: gone, and remembered.
        let here = try add("here", status: "synced")
        XCTAssertTrue(try store.delete(id: here))
        XCTAssertEqual(try db.read { try HiddenEntries.reason($0, id: here) }, .deleted)

        // Everywhere: emptied and hidden until the sync worker is done.
        let all = try add("secret", status: "synced")
        XCTAssertTrue(try store.delete(id: all, everywhere: true))
        XCTAssertEqual(try store.recentEntries(), [])
        XCTAssertEqual(try value("SELECT count(*) FROM entries WHERE text_content IS NULL AND sync_status = 'pending_remote_delete'"), 1)
        XCTAssertEqual(try store.search(SearchQuery(text: "secret")), [])

        // Never uploaded: just gone. The same while it waits: the sync notices.
        let local = try add("local")
        XCTAssertTrue(try store.delete(id: local, everywhere: true))
        XCTAssertNil(try db.read { try HiddenEntries.reason($0, id: local) })
        let queued = try add("queued", status: "pending_upload")
        XCTAssertTrue(try store.delete(id: queued))
        XCTAssertEqual(try value("SELECT count(*) FROM entries"), 1)
    }

    func testRetentionOnlyForgetsTheLocalCopyOfCloudEntries() throws {
        let day = Retention.dayMs
        let old = try add("old", status: "synced")
        let edited = try add("edited", status: "synced")
        let uploading = try add("uploading", status: "pending_upload")
        try db.write {
            try $0.execute(sql: "UPDATE entries SET last_used_at = 5")
            try $0.execute(sql: "UPDATE entries SET dirty = 1 WHERE id = ?", arguments: [edited])
        }
        XCTAssertEqual(try Retention.purgeExpired(db, dataDir: dir, nowMs: 100 * day), 1)
        XCTAssertEqual(Set(try store.recentEntries().map(\.id)), [edited, uploading])
        XCTAssertEqual(try db.read { try HiddenEntries.reason($0, id: old) }, .expired(lastUsedAt: 5))
    }

    func testAutoUploadQueuesNewEntries() throws {
        _ = try add("before")
        XCTAssertFalse(try store.autoUpload())
        try store.setAutoUpload(true)
        _ = try store.ingest(XCTUnwrap(store.textItem("after")), source: .shareSheet)
        let status = try db.read { try String.fetchOne($0, sql: "SELECT sync_status FROM entries WHERE preview_text = 'after'") }
        XCTAssertEqual(status, "pending_upload")
    }
}
