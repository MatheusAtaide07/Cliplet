import GRDB
import XCTest
@testable import ClipletCloud
@testable import ClipletKit

final class MemoryKeys: KeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    func load() -> String? { lock.withLock { value } }
    func save(_ key: String) { lock.withLock { value = key } }
    func delete() { lock.withLock { value = nil } }
}

/// Several devices sharing a project set up with clipletLinux/crates/sync/setup.sql: mostly the
/// scenarios of clipletLinux/crates/sync/src/tests.rs, against a real Postgres and PostgREST.
/// Skipped unless started by development/supabase/tests/run.sh.
final class LiveTests: XCTestCase {
    final class Phone {
        let store: Store
        let db: DatabaseQueue
        let keys = MemoryKeys()
        let cloud: Cloud
        let dir: URL

        init(_ name: String) throws {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("cliplet-live-\(UUIDv7.generate())")
            db = try ClipletDatabase.openInMemory()
            store = try Store(writer: db, dataDir: dir, device: DeviceInfo(name: name, platform: "ios"))
            cloud = Cloud(store: store, keys: keys)
        }

        /// Saves text, as if used at `used`.
        @discardableResult
        func add(_ text: String, used: Int64? = nil, send: Bool = true) throws -> String {
            try saved(XCTUnwrap(store.textItem(text)), used, send)
        }

        func addImage(_ data: Data, send: Bool = true) throws -> String {
            try saved(Item(kind: .image, mimeType: "image/png", fileName: "shot.png", previewText: "shot.png",
                           content: .file(store.stage(data: data, ext: "png"))), nil, send)
        }

        private func saved(_ item: Item, _ used: Int64?, _ send: Bool) throws -> String {
            guard case .new(let id, _, _, _) = try store.ingest(item, source: .clipboard) else { throw CloudError.notConnected }
            if let used { try exec("UPDATE entries SET last_used_at = ? WHERE id = ?", [used, id]) }
            if send { try store.queueUpload(id: id) }
            return id
        }

        func entry(_ id: String) throws -> EntrySummary? { try store.entry(id: id) }
        func ids() throws -> [String] { try db.read { try String.fetchAll($0, sql: "SELECT id FROM entries ORDER BY id") } }
        func file(_ id: String) throws -> Data? {
            try entry(id)?.filePath.flatMap(store.mediaURL).flatMap { try? Data(contentsOf: $0) }
        }
        func media() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: dir.path + "/media").sorted() }
        func sql<T: DatabaseValueConvertible>(_ q: String, _ a: StatementArguments = []) throws -> T? {
            try db.read { try T.fetchOne($0, sql: q, arguments: a) }
        }
        func exec(_ q: String, _ a: StatementArguments = []) throws { try db.write { try $0.execute(sql: q, arguments: a) } }
    }

    private var config: CloudConfig!
    private var phones: [Phone] = []

    override func setUp() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["CLIPLET_TEST_URL"], let key = env["CLIPLET_TEST_KEY"] else {
            throw XCTSkip("run through development/supabase/tests/run.sh")
        }
        config = try CloudConfig(url: url, key: key)
        try await server("truncate cliplet_devices, cliplet_boards, cliplet_entries")
        try await objects("DELETE")
    }

    override func tearDown() async throws {
        for p in phones { try? FileManager.default.removeItem(at: p.dir) }
        phones = []
    }

    @discardableResult
    private func server(_ sql: String) async throws -> String {
        var r = URLRequest(url: URL(string: config.url + "/__sql")!)
        r.httpMethod = "POST"
        r.httpBody = Data(sql.utf8)
        let (data, response) = try await URLSession.shared.data(for: r)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, sql)
        return String(decoding: data, as: UTF8.self)
    }

    /// The names in the stand-in's file storage.
    @discardableResult
    private func objects(_ method: String = "GET", _ query: String = "", body: Data? = nil) async throws -> [String] {
        var r = URLRequest(url: URL(string: config.url + "/__objects" + query)!)
        r.httpMethod = method
        r.httpBody = body
        return try JSONDecoder().decode([String].self, from: await URLSession.shared.data(for: r).0)
    }

    private func phone(_ name: String) async throws -> Phone {
        let p = try Phone(name)
        phones.append(p)
        try await p.cloud.connect(config)
        return p
    }

    private func two() async throws -> (Phone, Phone) { (try await phone("A"), try await phone("B")) }

    private func fails(_ expected: String, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("should have failed", line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(expected), error.localizedDescription, line: line)
        }
    }

    private let nothing = SyncReport()

    // MARK: -

    func testConnecting() async throws {
        let p = try Phone("A")
        phones.append(p)
        await fails("isn't connected") { try await p.cloud.sync() }
        let wrong = try CloudConfig(url: config.url, key: "sb_secret_wrong")
        await fails("refused the key") { try await p.cloud.connect(wrong) }
        let elsewhere = try CloudConfig(url: "http://127.0.0.1:9", key: "k")
        await fails("Can't reach") { try await p.cloud.connect(elsewhere) }
        var status = try await p.cloud.status()
        XCTAssertFalse(status.isConnected) // a failed try saves nothing
        XCTAssertNil(p.keys.load())

        try await p.cloud.connect(config)
        try await p.cloud.sync()
        status = try await p.cloud.status()
        XCTAssertEqual(status.projectURL, config.url)
        XCTAssertNotNil(status.lastSync)
        // The key is only in the Keychain.
        XCTAssertEqual(try p.sql("SELECT count(*) FROM settings WHERE value LIKE '%sb_secret%'"), 0)
    }

    func testMissingSetupIsExplained() async throws {
        let p = try await phone("A")
        try await server("update storage.buckets set id = 'x' where id = 'cliplet-media'")
        await fails("setup.sql") { try await p.cloud.sync() }
        try await server("update storage.buckets set id = 'cliplet-media' where id = 'x'")
        try await p.cloud.sync()
    }

    func testTextReachesTheOtherDevice() async throws {
        let (a, b) = try await two()
        let id = try a.add("hello from A"), kept = try a.add("never sent", send: false)
        var report = try await a.cloud.sync()
        XCTAssertEqual(report.uploaded, 1)
        XCTAssertEqual(try a.entry(id)?.syncStatus, .synced)
        XCTAssertEqual(try a.entry(kept)?.syncStatus, .localOnly)
        // Readable by the Linux app: plain content and hash.
        let row = try await server("select text_content, content_hash, device_id from cliplet_entries")
        XCTAssertTrue(row.contains("hello from A") && row.contains(ContentHasher.hash(text: "hello from A")), row)

        report = try await b.cloud.sync()
        XCTAssertEqual(report.received, 1)
        XCTAssertEqual(try b.store.clipSource(id: id)?.textContent, "hello from A")
        XCTAssertEqual(try b.entry(id)?.deviceName, "A")
        XCTAssertEqual(try b.store.search(SearchQuery(text: "hello")).map(\.id), [id])
        for p in [a, b] { // nothing left to do on either side
            report = try await p.cloud.sync()
            XCTAssertEqual(report, nothing)
        }
    }

    func testFiles() async throws {
        let (a, b) = try await two()
        let data = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let id = try a.addImage(data)
        try await a.cloud.sync()
        let names = try await objects()
        XCTAssertEqual(names, ["cliplet-media/\(id).png"])
        let report = try await b.cloud.sync()
        XCTAssertEqual([report.received, report.downloaded], [1, 1])
        XCTAssertEqual(try b.file(id), data)
        XCTAssertEqual(try b.entry(id)?.fileName, "shot.png")
    }

    func testLargeFilesWaitUntilAsked() async throws {
        let (a, b) = try await two()
        let id = try a.addImage(Data("big".utf8))
        try a.exec("UPDATE entries SET byte_size = ?", [SyncEngine.autoDownloadMax + 1])
        try await a.cloud.sync()
        try await b.cloud.sync()
        XCTAssertEqual(try b.entry(id)?.syncStatus, .remoteOnly)
        XCTAssertTrue(try b.store.queueDownload(id: id))
        try await b.cloud.sync()
        XCTAssertEqual(try b.file(id), Data("big".utf8))
    }

    func testDamagedDownloadsAreRefused() async throws {
        let (a, b) = try await two()
        let id = try a.addImage(Data("original".utf8))
        try await a.cloud.sync()
        try await objects("PUT", "?name=cliplet-media/\(id).png", body: Data("tampered".utf8))
        var report = try await b.cloud.sync()
        XCTAssertEqual([report.downloaded, report.failed], [0, 1])
        XCTAssertEqual(try b.entry(id)?.syncStatus, .remoteOnly)
        XCTAssertTrue(try XCTUnwrap(b.entry(id)?.syncError).contains("doesn't match"))
        XCTAssertEqual(try b.media(), [])
        try await objects("PUT", "?name=cliplet-media/\(id).png", body: Data("original".utf8))
        report = try await b.cloud.sync(retryFailed: true)
        XCTAssertEqual(report.downloaded, 1)
    }

    func testBoardsSyncBothWays() async throws {
        let (a, b) = try await two()
        let id = try a.add("in a board", send: false)
        let work = try a.store.createBoard(name: "Work", color: "#3B82F6")
        let own = try a.store.createBoard(name: "Private", color: "#EC4899")
        try a.store.setBoard(work, member: true, entryId: id)
        try a.store.queueUpload(id: id)
        try await a.cloud.sync()
        try await b.cloud.sync()
        XCTAssertEqual(try b.store.boards().map(\.name), ["Work"]) // boards without cloud entries stay local
        XCTAssertEqual(try b.entry(id)?.boardIds, [work])

        try b.store.setBoard(work, member: false, entryId: id)
        try b.store.updateBoard(id: work, name: "Office", color: "#22C55E")
        var report = try await b.cloud.sync()
        XCTAssertEqual(report.updated, 2)
        try await a.cloud.sync()
        XCTAssertEqual(try a.entry(id)?.boardIds, [])
        XCTAssertEqual(try a.store.boards().first { $0.id == work }?.name, "Office")

        // The private board goes to the cloud with the entry.
        try a.store.setBoard(own, member: true, entryId: id)
        try await a.cloud.sync()
        try await b.cloud.sync()
        XCTAssertEqual(try b.entry(id)?.boardIds, [own])

        // Deleting a board keeps its entries.
        try b.store.deleteBoard(id: own)
        try await b.cloud.sync()
        try await a.cloud.sync()
        XCTAssertEqual(try a.store.boards().map(\.id), [work])
        XCTAssertEqual(try a.entry(id)?.boardIds, [])
        for p in [a, b] {
            report = try await p.cloud.sync()
            XCTAssertEqual(report, nothing)
        }
    }

    func testDeletingEverywhere() async throws {
        let (a, b) = try await two()
        let image = try a.addImage(Data("img".utf8)), text = try a.add("bye")
        try await a.cloud.sync()
        try await b.cloud.sync()
        XCTAssertEqual(try b.media().count, 1)
        try b.store.delete(id: image, everywhere: true)
        try a.store.delete(id: text, everywhere: true)
        XCTAssertEqual(try b.media(), [])
        for p in [b, a, b] { try await p.cloud.sync() }
        XCTAssertEqual(try a.ids() + b.ids(), [])
        XCTAssertEqual(try a.media(), [])
        let left = try await objects()
        XCTAssertEqual(left, [])
        let rows = try await server("select count(*)::int n from cliplet_entries where deleted_at is not null and text_content is null")
        XCTAssertEqual(rows, #"[{"n":2}]"#)
    }

    func testRemovingFromThisDeviceOnly() async throws {
        let (a, b) = try await two()
        let gone = try a.add("not on B"), old = try a.add("old", used: 1000), before = try a.add("before", used: 1000)
        try await a.cloud.sync()
        try await b.cloud.sync()
        try b.store.delete(id: gone)
        try b.store.purgeExpired() // like at every start: entries in the cloud stay
        XCTAssertEqual(Set(try b.ids()), [old, before])
        // The cleanup once removed them, with a note. They come back, and only they.
        try b.exec("DELETE FROM entries WHERE id = ?", [before])
        try b.exec("INSERT INTO sync_state (key, value) VALUES (?, 'expired:1000')", ["hidden:" + before])
        try await b.cloud.sync()
        XCTAssertEqual(Set(try b.ids()), [old, before])
        // It stays away even when the row changes in the cloud, and stays on A.
        try a.store.touch(ids: [gone])
        try a.store.createBoard(name: "B", color: "#EF4444")
        try await a.cloud.sync()
        try await b.cloud.sync()
        XCTAssertEqual(Set(try b.ids()), [old, before])
        XCTAssertEqual(try a.ids().count, 3)
        // Deleting it for everyone also clears the note.
        try a.store.delete(id: gone, everywhere: true)
        try await a.cloud.sync()
        try await b.cloud.sync()
        XCTAssertEqual(try b.sql("SELECT count(*) FROM sync_state WHERE key LIKE 'hidden:%'"), 0)
    }

    func testLastUseOnlyMovesForward() async throws {
        let (a, b) = try await two()
        let id = try a.add("reused", used: 100)
        try await a.cloud.sync()
        try await b.cloud.sync()
        try b.exec("UPDATE entries SET last_used_at = 500")
        try a.exec("UPDATE entries SET last_used_at = 300")
        for p in [b, a, b] { try await p.cloud.sync() }
        XCTAssertEqual(try a.entry(id)?.lastUsedAt, 500)
        XCTAssertEqual(try b.entry(id)?.lastUsedAt, 500)
    }

    func testTheSameContentIsMerged() async throws {
        let (a, b) = try await two()
        let picture = Data("same picture".utf8)
        let theirs = try b.addImage(picture), textTheirs = try b.add("shared text", used: 50)
        try await b.cloud.sync()
        _ = try a.addImage(picture, send: false)
        let textMine = try a.add("shared text", used: 900, send: false)
        let board = try a.store.createBoard(name: "Mine", color: "#000000")
        try a.store.setBoard(board, member: true, entryId: textMine)

        let report = try await a.cloud.sync()
        XCTAssertEqual(report.downloaded, 0) // the file here is reused
        XCTAssertEqual(try a.ids(), [theirs, textTheirs].sorted())
        XCTAssertEqual(try a.media(), ["\(theirs).png"])
        XCTAssertEqual(try a.file(theirs), picture)
        XCTAssertEqual(try a.entry(textTheirs)?.boardIds, [board])
        XCTAssertEqual(try a.entry(textTheirs)?.lastUsedAt, 900)
        try await a.cloud.sync()
        try await b.cloud.sync()
        XCTAssertEqual(try b.entry(textTheirs)?.boardIds, [board])
        XCTAssertEqual(try b.entry(textTheirs)?.lastUsedAt, 900)
    }

    func testARefusedFileMarksOnlyThatEntry() async throws {
        let a = try await phone("A")
        let image = try a.addImage(Data(count: 2000)), text = try a.add("fine")
        try await objects("GET", "?max=1000")
        var report = try await a.cloud.sync()
        try await objects("GET", "?max=50000000")
        XCTAssertEqual([report.uploaded, report.failed], [1, 1])
        XCTAssertEqual(try a.entry(text)?.syncStatus, .synced)
        XCTAssertTrue(try XCTUnwrap(a.entry(image)?.syncError).contains("Larger than"))
        report = try await a.cloud.sync() // not retried by itself
        XCTAssertEqual(report, nothing)
        report = try await a.cloud.sync(retryFailed: true)
        XCTAssertEqual(report.uploaded, 1)
        XCTAssertNil(try a.entry(image)?.syncError)
    }

    func testMoreThanOnePage() async throws {
        let (a, b) = try await two()
        let n = SyncEngine.page * 2 + 50
        for i in 0..<n { try a.add("entry \(i)") }
        try await a.cloud.sync()
        let report = try await b.cloud.sync()
        XCTAssertEqual(report.received, n)
    }

    func testChangesDuringASync() async throws {
        let (a, b) = try await two()
        for i in 0..<20 { try a.add("bulk \(i)") }
        async let first = a.cloud.sync()
        let late = try a.add("added meanwhile")
        try await a.cloud.sync() // joins the running one, which then goes round again
        _ = try await first
        XCTAssertEqual(try a.entry(late)?.syncStatus, .synced)
        try await b.cloud.sync()
        XCTAssertEqual(try b.ids().count, 21)
    }

    func testDisconnectingAndAnotherProject() async throws {
        let (a, b) = try await two()
        let mine = try a.add("mine"), big = try b.addImage(Data("big".utf8))
        try b.exec("UPDATE entries SET byte_size = ?", [SyncEngine.autoDownloadMax + 1])
        for p in [a, b, a] { try await p.cloud.sync() }
        XCTAssertEqual(try a.entry(big)?.syncStatus, .remoteOnly)

        try await a.cloud.disconnect()
        XCTAssertNil(a.keys.load())
        XCTAssertEqual(try a.ids().count, 2)
        let later = try b.add("while A was away")
        try await b.cloud.sync()
        try await a.cloud.connect(config) // the same project: goes on where it stopped
        try await a.cloud.sync()
        XCTAssertEqual(try a.entry(later)?.syncStatus, .synced)

        // Another project: what is here is local again, what was only there goes.
        try a.exec("UPDATE sync_state SET value = 'https://other.supabase.co' WHERE key = 'project'")
        try await server("truncate cliplet_devices, cliplet_boards, cliplet_entries")
        try await a.cloud.sync()
        XCTAssertEqual(try a.entry(mine)?.syncStatus, .localOnly)
        XCTAssertNil(try a.entry(big))
        // An entry that came from another device can be sent to the new one.
        try a.store.queueUpload(id: later)
        let report = try await a.cloud.sync()
        XCTAssertEqual(report.uploaded, 1)
    }

    func testARemovedDeviceStopsSyncing() async throws {
        let a = try await phone("A")
        try await a.cloud.sync()
        try await server("update cliplet_devices set revoked_at = 1")
        for _ in 0..<2 { await fails("was removed") { try await a.cloud.sync() } }
    }
}
