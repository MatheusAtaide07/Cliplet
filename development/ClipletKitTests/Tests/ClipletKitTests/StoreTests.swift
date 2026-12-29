import GRDB
import XCTest
@testable import ClipletKit

final class StoreTests: XCTestCase {
    private var dir: URL!
    private var db: DatabaseQueue!
    private let phone = DeviceInfo(name: "Test iPhone", platform: "ios")

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cliplet-test-\(UUIDv7.generate())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        db = try ClipletDatabase.openInMemory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func store() throws -> Store {
        try Store(writer: db, dataDir: dir, device: phone)
    }

    private func mediaFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("media").path).sorted()
    }

    private func count(_ sql: String = "SELECT count(*) FROM entries") throws -> Int {
        try db.read { try Int.fetchOne($0, sql: sql) ?? -1 }
    }

    func testDeviceIsCreatedOnceAsIOS() throws {
        let a = try store().deviceId
        let b = try store().deviceId
        XCTAssertEqual(a, b)
        let platform = try db.read { try String.fetchOne($0, sql: "SELECT platform FROM devices WHERE is_current = 1") }
        XCTAssertEqual(platform, "ios")
    }

    func testTextIsInlineWithLinuxHashAndShareSource() throws {
        let s = try store()
        let item = try XCTUnwrap(s.textItem("ação rápida"))
        guard case .new(let id, .text, nil, let size) = try s.ingest(item, source: .shareSheet) else {
            return XCTFail("expected a new text entry")
        }
        XCTAssertEqual(size, Int64("ação rápida".utf8.count))
        let row = try XCTUnwrap(try db.read {
            try Row.fetchOne($0, sql: "SELECT * FROM entries WHERE id = ?", arguments: [id])
        })
        XCTAssertEqual(row["source"] as String, "share_sheet")
        XCTAssertEqual(row["sync_status"] as String, "local_only")
        XCTAssertEqual(row["text_content"] as String, "ação rápida")
        XCTAssertEqual(row["content_hash"] as String, ContentHasher.hash(text: "ação rápida"))
        XCTAssertNil(row["file_path"] as String?)
    }

    func testEmptyTextIsSkipped() throws {
        XCTAssertNil(try store().textItem("  \n\t "))
    }

    func testDuplicateTouchesInsteadOfInserting() throws {
        let s = try store()
        guard case .new(let id, _, _, _) = try s.ingest(XCTUnwrap(s.textItem("hello")), source: .clipboard) else {
            return XCTFail()
        }
        try db.write { try $0.execute(sql: "UPDATE entries SET last_used_at = 1 WHERE id = ?", arguments: [id]) }

        let again = try s.ingest(XCTUnwrap(s.textItem("hello")), source: .shareSheet)
        XCTAssertEqual(again, .duplicate(id: id, kind: "text", touched: true))
        XCTAssertEqual(try count(), 1)
        let used = try db.read { try Int64.fetchOne($0, sql: "SELECT last_used_at FROM entries") }
        XCTAssertGreaterThan(used ?? 0, 1)
    }

    func testColorAndLinkKinds() throws {
        let s = try store()
        let color = try XCTUnwrap(s.textItem("#FF5733"))
        XCTAssertEqual(color.kind, .color)
        XCTAssertEqual(color.previewText, "#ff5733")
        XCTAssertEqual(try XCTUnwrap(s.textItem("https://example.com")).kind, .link)
    }

    func testLargeTextGoesToAFile() throws {
        try db.write { try $0.execute(sql: "UPDATE settings SET value = '10' WHERE key = 'inline_max_bytes'") }
        let s = try store()
        XCTAssertEqual(s.inlineMax, 10)
        let text = String(repeating: "x", count: 50)
        guard case .new(_, .text, let path?, 50) = try s.ingest(XCTUnwrap(s.textItem(text)), source: .clipboard) else {
            return XCTFail("expected a text entry stored as a file")
        }
        XCTAssertTrue(path.hasPrefix("media/") && path.hasSuffix(".txt"))
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent(path), encoding: .utf8), text)
        // Same hash as if it were inline, so it dedups against the same text from Linux.
        let hash = try db.read { try String.fetchOne($0, sql: "SELECT content_hash FROM entries") }
        XCTAssertEqual(hash, ContentHasher.hash(text: text))
    }

    func testFileIngestAndDuplicateRemovesTempFile() throws {
        let s = try store()
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        let item = Item(kind: .image, mimeType: "image/png", fileName: "pic.png", previewText: "pic.png",
                        content: .file(try s.stage(data: png, ext: "png")))
        guard case .new(let id, .image, let path?, 7) = try s.ingest(item, source: .shareSheet) else {
            return XCTFail("expected a new image")
        }
        XCTAssertEqual(path, "media/\(id).png")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(path)), png)

        // The same bytes again: no new row, and the staged temp file is gone.
        do {
            let dup = Item(kind: .image, mimeType: "image/png", fileName: nil, previewText: nil,
                           content: .file(try s.stage(data: png, ext: "png")))
            XCTAssertEqual(try s.ingest(dup, source: .clipboard), .duplicate(id: id, kind: "image", touched: true))
        }
        XCTAssertEqual(try mediaFiles(), ["\(id).png"])
        XCTAssertEqual(try count(), 1)
    }

    func testStageFromFileStreamsAndHashes() throws {
        let s = try store()
        let src = dir.appendingPathComponent("big.bin")
        let bytes = Data((0..<200_000).map { UInt8($0 % 251) })
        try bytes.write(to: src)
        let staged = try s.stage(contentsOf: src, ext: "BIN")
        XCTAssertEqual(staged.size, 200_000)
        XCTAssertEqual(staged.hash, ContentHasher.hash(bytes))
        XCTAssertEqual(staged.ext, "bin")
    }

    func testDeleteRemovesRowAndFile() throws {
        let s = try store()
        let item = Item(kind: .file, mimeType: "application/pdf", fileName: "a.pdf", previewText: "a.pdf",
                        content: .file(try s.stage(data: Data("pdf".utf8), ext: "pdf")))
        guard case .new(let id, _, let path?, _) = try s.ingest(item, source: .shareSheet) else { return XCTFail() }
        XCTAssertTrue(try Entries.delete(db, dataDir: dir, id: id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(path).path))
        XCTAssertFalse(try Entries.delete(db, dataDir: dir, id: id))
    }

    func testListRecentNewestFirst() throws {
        let s = try store()
        _ = try s.ingest(XCTUnwrap(s.textItem("first")), source: .shareSheet)
        _ = try s.ingest(XCTUnwrap(s.textItem("second")), source: .clipboard)
        try db.write { try $0.execute(sql: "UPDATE entries SET last_used_at = 5 WHERE preview_text = 'first'") }
        let list = try db.read { try Entries.listRecent($0) }
        XCTAssertEqual(list.map(\.previewText), ["second", "first"])
        XCTAssertTrue(list.allSatisfy { $0.fromThisDevice && $0.deviceName == "Test iPhone" })
        let src = try db.read { try Entries.clipSource($0, id: list[0].id) }
        XCTAssertEqual(src?.textContent, "second")
    }

    func testFullText() throws {
        let s = try store()
        func id(_ item: Item?) throws -> String {
            guard case .new(let id, _, _, _) = try s.ingest(XCTUnwrap(item), source: .clipboard) else { throw ClipletError.noContent }
            return id
        }
        let long = String(repeating: "ação ", count: 200) // more than the preview, less than a file
        XCTAssertEqual(try s.fullText(id: id(s.textItem(long))), long)
        let big = String(repeating: "0123456789", count: 10_000) // in a file
        let bigId = try id(s.textItem(big))
        XCTAssertNotNil(try s.clipSource(id: bigId)?.filePath)
        XCTAssertEqual(try s.fullText(id: bigId), big)
        XCTAssertEqual(try s.fullText(id: bigId, maxBytes: 10), "0123456789")
        XCTAssertNil(try s.fullText(id: "missing"))
    }

    func testRetentionKeepsRecentAndBoardEntries() throws {
        let s = try store()
        let day: Int64 = 24 * 60 * 60 * 1000
        let now = 100 * day
        for text in ["old", "boarded", "fresh"] {
            _ = try s.ingest(XCTUnwrap(s.textItem(text)), source: .shareSheet)
        }
        try db.write { db in
            try db.execute(sql: "UPDATE entries SET last_used_at = ? WHERE preview_text IN ('old', 'boarded')",
                           arguments: [now - 31 * day])
            try db.execute(sql: "UPDATE entries SET last_used_at = ? WHERE preview_text = 'fresh'",
                           arguments: [now - day])
            try db.execute(sql: """
                INSERT INTO boards (id, name, color, created_at, updated_at) VALUES ('b', 'B', '#FF0000', 0, 0)
                """)
            try db.execute(sql: """
                INSERT INTO entry_boards (entry_id, board_id, added_at)
                SELECT id, 'b', 0 FROM entries WHERE preview_text = 'boarded'
                """)
        }
        XCTAssertEqual(try Retention.purgeExpired(db, dataDir: dir, nowMs: now), 1)
        let left = try db.read { try String.fetchAll($0, sql: "SELECT preview_text FROM entries ORDER BY preview_text") }
        XCTAssertEqual(left, ["boarded", "fresh"])
    }

    func testLeftoverTempFilesOnlyRemovedWhenOld() throws {
        let media = dir.appendingPathComponent("media")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let fresh = media.appendingPathComponent(".tmp-fresh")
        let stale = media.appendingPathComponent(".tmp-stale")
        try Data().write(to: fresh)
        try Data().write(to: stale)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)],
                                              ofItemAtPath: stale.path)
        _ = try store()
        XCTAssertEqual(try mediaFiles(), [".tmp-fresh"])
    }
}
