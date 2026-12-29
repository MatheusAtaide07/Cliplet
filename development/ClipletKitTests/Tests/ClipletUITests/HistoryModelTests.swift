import GRDB
import XCTest
@testable import ClipletKit
import ClipletUI

/// What the iOS and Mac apps do with the history, without a clipboard or a cloud.
@MainActor
final class HistoryModelTests: XCTestCase {
    private var dir: URL!
    private var store: Store!
    private var model: HistoryModel!
    private var clipboard: [String?] = []

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cliplet-ui-\(UUIDv7.generate())")
        store = try Store(writer: ClipletDatabase.openInMemory(), dataDir: dir, device: DeviceInfo(name: "t", platform: "macos"))
        model = HistoryModel { [unowned self] sources, _ in clipboard += sources.map(\.textContent) }
        for i in 1...7 {
            _ = try store.ingest(XCTUnwrap(store.textItem("note \(i)")), source: .clipboard)
            try await Task.sleep(for: .milliseconds(3)) // each used at its own time
        }
        model.start(store)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    func testFilters() {
        model.filters.text = "note 1"
        model.reload()
        XCTAssertEqual(model.entries.map(\.previewText), ["note 1"])
        model.filters = Filters()
        model.reload()
        XCTAssertEqual(model.entries.count, 7)
    }

    func testCopying() throws {
        let last = try XCTUnwrap(model.entries.last)
        var copied = 0
        model.copy(last) { copied += 1 }
        XCTAssertEqual(clipboard, ["note 1"])
        XCTAssertEqual(copied, 1)
        XCTAssertEqual(model.entries.first?.id, last.id)

        model.delete(last)
        model.finishDeleting()
        model.copy(last) { copied += 1 } // gone
        XCTAssertEqual(copied, 1)
        XCTAssertEqual(clipboard.count, 1)
    }

    func testUndoingADeletion() throws {
        let entry = model.entries[2]
        try model.saveBoard(nil, name: "Work", color: "#22C55E", adding: entry.id)
        model.delete(entry)
        XCTAssertFalse(model.entries.contains { $0.id == entry.id })
        model.undoDelete()
        XCTAssertTrue(model.deleting.isEmpty)
        XCTAssertEqual(model.entries[2].id, entry.id)
        XCTAssertEqual(model.entries[2].boardIds.count, 1)
        model.finishDeleting() // nothing is waiting any more
        XCTAssertNotNil(try store.entry(id: entry.id))
    }

    func testDeletingForGood() async throws {
        let first = model.entries[0], second = model.entries[1]
        model.delete(first)
        model.delete(second) // only the last one can be undone
        XCTAssertNil(try store.entry(id: first.id))
        XCTAssertNotNil(try store.entry(id: second.id))
        try await Task.sleep(for: .seconds(6))
        XCTAssertTrue(model.deleting.isEmpty)
        XCTAssertNil(try store.entry(id: second.id))
        XCTAssertEqual(model.entries.count, 5)
    }

    func testCopyingADeletedEntryAgainKeepsIt() throws {
        let last = try XCTUnwrap(model.entries.last)
        model.delete(last)
        _ = try store.ingest(XCTUnwrap(store.textItem("note 1")), source: .clipboard)
        model.reload()
        XCTAssertTrue(model.deleting.isEmpty)
        XCTAssertEqual(model.entries.first?.id, last.id)
    }

    /// The last sync before the deletion counts may have uploaded it.
    func testDeletingWhatWasSentMeanwhile() async throws {
        model.send(model.entries[0])
        let entry = model.entries[0]
        model.delete(entry)
        try await store.writer.write {
            try $0.execute(sql: "UPDATE entries SET sync_status = 'synced' WHERE id = ?", arguments: [entry.id])
        }
        model.finishDeleting()
        let status = try await store.writer.read {
            try String.fetchOne($0, sql: "SELECT sync_status FROM entries WHERE id = ?", arguments: [entry.id])
        }
        XCTAssertEqual(status, "pending_remote_delete")
    }

    /// In the order they were selected, also when a search hides some of them.
    func testCopyingSeveral() throws {
        let (a, b, c, d) = (model.entries[3], model.entries[1], model.entries[6], model.entries[0])
        model.startSelecting(a)
        [b, d, c].forEach(model.toggleSelected)
        model.toggleSelected(d) // left out again
        XCTAssertEqual([a, b, c, d].map(model.selectedPosition), [1, 2, 3, nil])
        model.filters.text = "note 1"
        model.reload()
        XCTAssertEqual(model.selection?.map(\.id), [a, b, c].map(\.id))
        var copied = 0
        model.copy(try XCTUnwrap(model.selection)) { copied += 1 }
        XCTAssertEqual(clipboard, ["note 4", "note 6", "note 1"])
        XCTAssertEqual(copied, 1)
        XCTAssertNil(model.selection)
        model.filters = Filters()
        model.reload()
        XCTAssertEqual(model.entries.prefix(3).map(\.id), [a, b, c].map(\.id))
    }

    func testDeletingSeveral() throws {
        let gone = [model.entries[4], model.entries[0]], again = model.entries[2]
        let before = model.entries.map(\.id)
        model.startSelecting()
        (gone + [again]).forEach(model.toggleSelected)
        model.delete(try XCTUnwrap(model.selection))
        XCTAssertNil(model.selection)
        XCTAssertEqual(model.entries.count, 4)
        model.undoDelete()
        XCTAssertEqual(model.entries.map(\.id), before)

        model.delete(gone + [again])
        try store.touch(ids: [again.id]) // copied again meanwhile: only that one stays
        model.reload()
        XCTAssertEqual(model.deleting.count, 2)
        model.finishDeleting()
        XCTAssertEqual(model.entries.count, 5)
        XCTAssertNotNil(try store.entry(id: again.id))
        for entry in gone { XCTAssertNil(try store.entry(id: entry.id)) }
    }

    /// Another device or the cleanup may delete an entry while it is selected.
    func testASelectedEntryThatIsGone() throws {
        let entries = Array(model.entries.prefix(3))
        model.startSelecting()
        entries.forEach(model.toggleSelected)
        try store.delete(id: entries[1].id)
        model.copy(entries)
        XCTAssertTrue(clipboard.isEmpty)
        XCTAssertEqual(model.selection?.map(\.id), [entries[0].id, entries[2].id])
    }

    func testRetention() async throws {
        XCTAssertEqual(model.retentionDays, 30)
        let old = nowMs() - 10 * 24 * 60 * 60 * 1000
        try await store.writer.write {
            try $0.execute(sql: "UPDATE entries SET last_used_at = ? WHERE preview_text IN ('note 1', 'note 2')", arguments: [old])
        }
        model.reload()
        XCTAssertEqual(model.expiredCount(days: 15), 0)
        XCTAssertEqual(model.expiredCount(days: 7), 2)
        XCTAssertEqual(model.expiredCount(days: 0), 0)
        model.setRetention(days: 0)
        XCTAssertEqual(model.entries.count, 7)
        model.setRetention(days: 7)
        XCTAssertEqual(model.entries.count, 5)
        XCTAssertEqual(try store.retentionDays(), 7)
    }

    func testBoards() throws {
        let entry = model.entries[2]
        try model.saveBoard(nil, name: "Work", color: "#22C55E", adding: entry.id)
        let board = try XCTUnwrap(model.boards.first)
        model.filters.boardId = board.id
        model.reload()
        XCTAssertEqual(model.entries.map(\.id), [entry.id])

        model.setBoard(board, member: false, entryId: entry.id)
        XCTAssertTrue(model.entries.isEmpty)
        model.deleteBoard(board) // its filter goes with it
        XCTAssertNil(model.filters.boardId)
        XCTAssertEqual(model.entries.count, 7)
        XCTAssertThrowsError(try model.saveBoard(nil, name: " ", color: "#22C55E"))
    }

    func testSendingWaitsForTheCloud() throws {
        model.send(model.entries[0])
        XCTAssertEqual(model.entries[0].syncStatus, .pendingUpload)
        XCTAssertEqual(model.cloudSymbol, "externaldrive.badge.plus")
    }
}
