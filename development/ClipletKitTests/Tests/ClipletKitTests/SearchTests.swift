import GRDB
import XCTest
@testable import ClipletKit

/// The cases of clipletLinux/crates/core/src/search.rs and format.js, plus what iOS adds.
final class SearchTests: XCTestCase {
    private var db: DatabaseQueue!
    private var device = ""

    override func setUpWithError() throws {
        db = try ClipletDatabase.openInMemory()
        device = try db.write { try ClipletDatabase.currentDevice($0, DeviceInfo(name: "iPhone", platform: "ios")) }
    }

    @discardableResult
    private func add(_ kind: Kind, _ text: String, at ms: Int64) throws -> String {
        let id = UUIDv7.generate()
        try db.write {
            try ClipletDatabase.insertEntry($0, .init(
                id: id, deviceId: device, kind: kind, source: .clipboard, contentHash: id, previewText: text,
                textContent: text, filePath: nil, fileName: nil, mimeType: nil, byteSize: 1), nowMs: ms)
        }
        return id
    }

    private func ids(_ q: SearchQuery, limit: Int = 500) throws -> [String] {
        try db.read { try Entries.search($0, q, limit: limit) }.map(\.id)
    }

    func testFtsQueryQuotesAndPrefixes() {
        XCTAssertNil(SearchQuery.ftsQuery("  "))
        XCTAssertEqual(SearchQuery.ftsQuery("foo bar"), "\"foo\"* \"bar\"*")
        XCTAssertEqual(SearchQuery.ftsQuery("a\"b"), "\"a\"\"b\"*")
        XCTAssertEqual(SearchQuery.ftsQuery("-x OR:y"), "\"-x\"* \"OR:y\"*")
    }

    func testTextSearchPrefixAccentsAndAllWords() throws {
        let a = try add(.text, "Reunião amanhã às dez", at: 1)
        try add(.text, "outra coisa", at: 2)
        XCTAssertEqual(try ids(SearchQuery(text: "reuniao")), [a])
        XCTAssertEqual(try ids(SearchQuery(text: "reun aman")), [a])
        XCTAssertEqual(try ids(SearchQuery(text: "reun coisa")), [])
        XCTAssertEqual(try ids(SearchQuery(text: "\"(*-:")), []) // FTS5 syntax is taken literally
        XCTAssertEqual(try ids(SearchQuery(text: "   ")).count, 2)
    }

    func testKindDeviceDateAndLimit() throws {
        let t = try add(.text, "t", at: 100)
        let l = try add(.link, "https://x.dev", at: 200)
        XCTAssertEqual(try ids(SearchQuery()), [l, t])
        XCTAssertEqual(try ids(SearchQuery(), limit: 1), [l])
        XCTAssertEqual(try ids(SearchQuery(kind: .link)), [l])
        XCTAssertEqual(try ids(SearchQuery(deviceId: device)).count, 2)
        XCTAssertEqual(try ids(SearchQuery(deviceId: "other")), [])
        XCTAssertEqual(try ids(SearchQuery(usedFrom: 100, usedTo: 200)), [t]) // upper bound excluded
        XCTAssertEqual(try ids(SearchQuery(usedFrom: 101)), [l])
    }

    func testBoardFilterCombinesWithText() throws {
        let a = try add(.text, "red apple", at: 1)
        let b = try add(.text, "red car", at: 2)
        try add(.text, "red loose", at: 3)
        let (b1, b2) = try db.write { db -> (String, String) in
            let b1 = try Boards.create(db, name: "Work", color: "#3B82F6", nowMs: 0)
            let b2 = try Boards.create(db, name: "Home", color: "#22C55E", nowMs: 0)
            for (e, board) in [(a, b1), (a, b2), (b, b1)] {
                try Boards.set(db, entryId: e, boardId: board, member: true, nowMs: 0)
            }
            return (b1, b2)
        }
        XCTAssertEqual(try ids(SearchQuery(boardId: b1)), [b, a])
        XCTAssertEqual(try ids(SearchQuery(text: "apple", boardId: b1)), [a])
        let row = try XCTUnwrap(db.read { try Entries.search($0, SearchQuery(boardId: b2)) }.first)
        XCTAssertEqual(Set(row.boardIds), [b1, b2])
    }

    func testRemoteDeletesAreHiddenAndRemoteOnlyIsListed() throws {
        let gone = try add(.text, "gone", at: 1)
        let cloud = try add(.text, "cloud", at: 2)
        try db.write {
            try $0.execute(sql: "UPDATE entries SET sync_status = 'pending_remote_delete' WHERE id = ?", arguments: [gone])
            try $0.execute(sql: "UPDATE entries SET sync_status = 'remote_only', text_content = NULL WHERE id = ?", arguments: [cloud])
        }
        let rows = try db.read { try Entries.search($0, SearchQuery()) }
        XCTAssertEqual(rows.map(\.id), [cloud])
        XCTAssertTrue(rows[0].needsDownload)
    }

    func testDateRanges() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Sao_Paulo"))
        func ms(_ y: Int, _ m: Int, _ d: Int) -> Int64 {
            Int64(cal.date(from: DateComponents(year: y, month: m, day: d))!.timeIntervalSince1970 * 1000)
        }
        // Sunday 20 December 2026: its week started on Monday the 14th.
        let sunday = cal.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 15))!
        func check(_ f: DateFilter, _ from: Int64, _ to: Int64?, now: Date = sunday, line: UInt = #line) {
            let r = f.range(now: now, calendar: cal)
            XCTAssertEqual(r.from, from, line: line)
            XCTAssertEqual(r.to, to, line: line)
        }
        check(.today, ms(2026, 12, 20), nil)
        check(.yesterday, ms(2026, 12, 19), ms(2026, 12, 20))
        check(.thisWeek, ms(2026, 12, 14), nil)
        check(.lastWeek, ms(2026, 12, 7), ms(2026, 12, 14))
        check(.last30Days, ms(2026, 11, 21), nil)
        let monday = cal.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 0))!
        check(.thisWeek, ms(2026, 12, 21), nil, now: monday)
        check(.lastWeek, ms(2026, 12, 14), ms(2026, 12, 21), now: monday)
    }

    func testYesterdayAcrossDaylightSaving() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let now = cal.date(from: DateComponents(year: 2026, month: 11, day: 2, hour: 9))! // clocks went back on the 1st
        let r = DateFilter.yesterday.range(now: now, calendar: cal)
        XCTAssertEqual(try XCTUnwrap(r.to) - r.from, 25 * 3_600_000)
    }
}
