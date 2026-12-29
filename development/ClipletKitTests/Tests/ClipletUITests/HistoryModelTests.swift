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
        model = HistoryModel { [unowned self] source, _ in clipboard.append(source.textContent) }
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
        model.copy(last) { copied += 1 } // gone
        XCTAssertEqual(copied, 1)
        XCTAssertEqual(clipboard.count, 1)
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
        XCTAssertEqual(model.cloudSymbol, "icloud.slash")
    }
}
