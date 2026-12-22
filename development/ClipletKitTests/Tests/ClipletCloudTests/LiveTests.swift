import CoreGraphics
import GRDB
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ClipletCloud
@testable import ClipletKit

final class MemoryCredentials: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: SpaceCredentials?
    func load() -> SpaceCredentials? { lock.withLock { value } }
    func save(_ c: SpaceCredentials) { lock.withLock { value = c } }
    func delete() { lock.withLock { value = nil } }
}

/// Several devices syncing through a real Postgres and PostgREST with the migrations applied,
/// and the real Edge Function. Skipped unless started by development/supabase/tests/run.sh.
final class LiveTests: XCTestCase {
    final class Phone {
        let store: Store
        let db: DatabaseQueue
        let credentials = MemoryCredentials()
        let space: CloudSpace
        let dir: URL

        init(_ name: String, platform: String = "ios") throws {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("cliplet-live-\(UUIDv7.generate())")
            db = try ClipletDatabase.openInMemory()
            let info = DeviceInfo(name: name, platform: platform)
            store = try Store(writer: db, dataDir: dir, device: info)
            space = CloudSpace(store: store, credentials: credentials, device: info)
        }

        @discardableResult
        func add(_ text: String, send: Bool = true) throws -> String {
            guard case .new(let id, _, _, _) = try store.ingest(XCTUnwrap(store.textItem(text)), source: .clipboard)
            else { throw CloudError.badResponse }
            if send { try store.queueUpload(id: id) }
            return id
        }

        func addFile(_ data: Data, _ kind: Kind, name: String, mime: String, ext: String) throws -> String {
            let item = Item(kind: kind, mimeType: mime, fileName: name, previewText: name,
                            content: .file(try store.stage(data: data, ext: ext)))
            guard case .new(let id, _, _, _) = try store.ingest(item, source: .shareSheet) else { throw CloudError.badResponse }
            try store.queueUpload(id: id)
            return id
        }

        func entry(_ id: String) throws -> EntrySummary? { try store.recentEntries().first { $0.id == id } }
        func sql<T: DatabaseValueConvertible>(_ q: String, _ a: StatementArguments = []) throws -> T? {
            try db.read { try T.fetchOne($0, sql: q, arguments: a) }
        }
        func exec(_ q: String, _ a: StatementArguments = []) throws { try db.write { try $0.execute(sql: q, arguments: a) } }
    }

    private var project: ProjectConfig!
    private var phones: [Phone] = []

    override func setUp() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["CLIPLET_TEST_URL"], let key = env["CLIPLET_TEST_KEY"] else {
            throw XCTSkip("run through development/supabase/tests/run.sh")
        }
        project = try ProjectConfig(url: url, apiKey: key)
        try await server("truncate devices, entries, boards, entry_boards, space_settings, app.vault, app.pairing_codes, app.storage_gc cascade")
    }

    override func tearDown() async throws {
        for p in phones { try? FileManager.default.removeItem(at: p.dir) }
        phones = []
    }

    @discardableResult
    private func server(_ sql: String) async throws -> String {
        var r = URLRequest(url: project.url.appendingPathComponent("__sql"))
        r.httpMethod = "POST"
        r.httpBody = Data(sql.utf8)
        let (data, response) = try await URLSession.shared.data(for: r)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, sql)
        return String(decoding: data, as: UTF8.self)
    }

    private func objects() async throws -> String {
        String(decoding: try await URLSession.shared.data(from: project.url.appendingPathComponent("__objects")).0, as: UTF8.self)
    }

    private func phone(_ name: String, platform: String = "ios") throws -> Phone {
        let p = try Phone(name, platform: platform)
        phones.append(p)
        return p
    }

    private func pair(_ new: Phone, with old: Phone) async throws {
        try await new.space.join(PairingPayload(parsing: old.space.pairingCode().text))
    }

    /// Two devices in one space.
    private func twoPhones() async throws -> (Phone, Phone) {
        let a = try phone("iPhone A"), b = try phone("iPad B", platform: "ipados")
        try await a.space.createSpace(project)
        try await pair(b, with: a)
        return (a, b)
    }

    private func assertFails(_ expected: String, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("should have failed", line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(expected), error.localizedDescription, line: line)
        }
    }

    // MARK: - Joining

    func testJoiningASpace() async throws {
        let a = try phone("A"), b = try phone("B"), c = try phone("C")
        try await a.space.createSpace(project)
        let code = try await a.space.status().unsavedRecoveryCode
        try await a.space.confirmRecoveryCodeSaved()
        let after = try await a.space.status()
        XCTAssertNil(after.unsavedRecoveryCode)
        XCTAssertTrue(after.isConnected)

        // Only the first device can create the space.
        await assertFails("space already set up") { try await b.space.createSpace(project) }
        XCTAssertNil(b.credentials.load())

        let qr = try await a.space.pairingCode()
        XCTAssertEqual(qr.expires.timeIntervalSinceNow, 600, accuracy: 30)
        let pairing = try PairingPayload(parsing: qr.text)
        try await b.space.join(pairing)
        await assertFails("invalid or expired code") { try await c.space.join(pairing) } // single use
        XCTAssertNil(c.credentials.load())

        await assertFails("invalid recovery code") { try await c.space.recover(project, code: .generate()) }
        try await c.space.recover(project, code: RecoveryCode(parsing: XCTUnwrap(code)))
        XCTAssertEqual(c.credentials.load()?.spaceKey, a.credentials.load()?.spaceKey)
        XCTAssertEqual(b.credentials.load()?.spaceKey, a.credentials.load()?.spaceKey)

        // A new recovery code replaces the old one.
        try await b.space.newRecoveryCode()
        let new = try await b.space.status().unsavedRecoveryCode
        let d = try phone("D")
        await assertFails("invalid recovery code") { try await d.space.recover(project, code: RecoveryCode(parsing: XCTUnwrap(code))) }
        try await d.space.recover(project, code: RecoveryCode(parsing: XCTUnwrap(new)))
        try await d.space.sync()
        XCTAssertEqual(Set(try d.store.devices().map(\.name)), ["A", "B", "C", "D"])
        XCTAssertEqual(try d.store.devices()[0].name, "D")

        // The server never sees the token or the key.
        let dump = try await server("select d::text as d, (select v::text from app.vault v) as v from devices d")
        XCTAssertFalse(dump.contains(try XCTUnwrap(a.credentials.load()).token))
        XCTAssertFalse(dump.contains(try XCTUnwrap(a.credentials.load()).spaceKey.map { String(format: "%02x", $0) }.joined()))
    }

    func testAJoinWhoseAnswerWasLostIsFinished() async throws {
        let a = try phone("A")
        try await a.space.createSpace(project)
        var c = try XCTUnwrap(a.credentials.load())
        c.enrolled = false // as if the app was killed before the answer
        a.credentials.save(c)
        let before = try await a.space.status()
        XCTAssertFalse(before.isConnected)
        try await a.space.createSpace(project) // would fail with "already set up"
        let after = try await a.space.status()
        XCTAssertTrue(after.isConnected)
        XCTAssertNotNil(after.unsavedRecoveryCode)
        try await a.space.sync()
    }

    func testMissingTablesAreExplained() async throws {
        let a = try phone("A")
        let api = SupabaseAPI(project: project, token: nil, session: .shared)
        await assertFails("supabase/migrations") { try await api.rpc("no_such_function") }
        let wrong = try ProjectConfig(url: project.url.absoluteString, apiKey: "nope")
        await assertFails("Invalid API key") { try await a.space.createSpace(wrong) }
        let nobody = try ProjectConfig(url: "http://127.0.0.1:1", apiKey: "nope")
        await assertFails("Couldn't reach the cloud") { try await a.space.createSpace(nobody) }
    }

    // MARK: - Entries

    func testEntriesTravelEncryptedAndOnlyWhenSent() async throws {
        let (a, b) = try await twoPhones()
        let text = try a.add("Reunião secreta amanhã"), link = try a.add("https://secret.example.com/x")
        try a.add("never sent", send: false)
        let board = try a.store.createBoard(name: "Trabalho secreto", color: "#3B82F6")
        try a.store.setBoard(board, member: true, entryId: text)
        try a.store.createBoard(name: "Unused", color: "#22C55E")
        try await a.space.sync()
        XCTAssertEqual(try a.entry(text)?.syncStatus, .synced)

        try await b.space.sync()
        let seen = try b.store.recentEntries()
        XCTAssertEqual(Set(seen.map(\.id)), [text, link])
        XCTAssertTrue(seen.allSatisfy { $0.syncStatus == .remoteOnly && !$0.fromThisDevice && $0.deviceName == "iPhone A" })
        XCTAssertEqual(try b.store.boards().map(\.name), ["Trabalho secreto"]) // the unused one stays local
        XCTAssertEqual(try b.entry(text)?.boardIds, [board])
        // Filters work on what hasn't been downloaded.
        XCTAssertEqual(try b.store.search(SearchQuery(text: "reuniao")).map(\.id), [text])
        XCTAssertEqual(try b.store.search(SearchQuery(kind: .link, deviceId: a.store.deviceId)).map(\.id), [link])
        XCTAssertEqual(try b.store.search(SearchQuery(boardId: board)).map(\.id), [text])
        XCTAssertEqual(try b.sql("SELECT count(*) FROM entries WHERE dirty = 1"), 0)
        XCTAssertNil(try b.store.clipSource(id: text)?.textContent)

        try b.store.queueDownload(id: text)
        try await b.space.sync()
        XCTAssertEqual(try b.store.clipSource(id: text)?.textContent, "Reunião secreta amanhã")
        XCTAssertEqual(try b.entry(text)?.syncStatus, .synced)
        XCTAssertEqual(try b.entry(link)?.syncStatus, .remoteOnly)

        // Copying the same text on B now finds the entry instead of adding another.
        XCTAssertEqual(try b.store.ingest(XCTUnwrap(b.store.textItem("Reunião secreta amanhã")), source: .clipboard),
                       .duplicate(id: text, kind: "text", touched: true))

        let dump = try await server("""
            select (select json_agg(encode(payload_enc, 'escape') || encode(preview_enc, 'escape')) from entries) e,
                   (select json_agg(e) from entries e) r, (select json_agg(encode(name_enc, 'escape')) from boards) b
            """)
        XCTAssertTrue(dump.contains(text)) // the dump does have the rows
        for secret in ["secret", "Reuni", "Trabalho", "never"] { XCTAssertFalse(dump.contains(secret), secret) }
    }

    func testImagesAndLargeFiles() async throws {
        let (a, b) = try await twoPhones()
        // Noise, so the PNG stays large.
        let side = 400
        var pixels = (0..<side * side * 4).map { _ in UInt8.random(in: 0...255) }
        let context = try XCTUnwrap(CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let png = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        XCTAssertGreaterThan(png.length, 200_000)

        let image = try a.addFile(png as Data, .image, name: "férias.png", mime: "image/png", ext: "png")
        let pdf = Data("%PDF small".utf8)
        let small = try a.addFile(pdf, .file, name: "a.pdf", mime: "application/pdf", ext: "pdf")
        let longText = String(repeating: "linha ", count: 20_000)
        let long = try a.add(longText)
        try await a.space.sync()
        XCTAssertEqual(try a.store.recentEntries().map(\.syncError), [nil, nil, nil])
        let stored = try await objects()
        XCTAssertTrue(stored.contains("media/\(image)") && stored.contains("media/\(long)"))
        XCTAssertFalse(stored.contains("media/\(small)")) // small files live in the row

        try await b.space.sync()
        let row = try XCTUnwrap(b.entry(image))
        XCTAssertEqual(row.fileName, "férias.png")
        XCTAssertEqual(row.mimeType, "image/png")
        let thumb = try XCTUnwrap(row.thumbnail)
        XCTAssertLessThanOrEqual(thumb.count, Thumbnail.maxBytes)
        XCTAssertNotNil(CGImageSourceCreateWithData(thumb as CFData, nil))

        for id in [image, small, long] { try b.store.queueDownload(id: id) }
        try await b.space.sync()
        func content(_ id: String) throws -> Data {
            try Data(contentsOf: XCTUnwrap(b.store.mediaURL(XCTUnwrap(b.entry(id)?.filePath))))
        }
        XCTAssertEqual(try content(image), png as Data)
        XCTAssertEqual(try content(small), pdf)
        XCTAssertEqual(try b.entry(small)?.filePath, "media/\(small).pdf")
        XCTAssertEqual(String(decoding: try content(long), as: UTF8.self), longText)
        XCTAssertEqual(try b.sql("SELECT content_hash FROM entries WHERE id = ?", [image]), ContentHasher.hash(png as Data))

        // Deleting everywhere also removes the file from the bucket.
        try b.store.delete(id: image, everywhere: true)
        try await b.space.sync()
        let left = try await objects()
        XCTAssertFalse(left.contains("media/\(image)"))
        XCTAssertTrue(left.contains("media/\(long)"))
    }

    func testDeletingHereOrEverywhere() async throws {
        let (a, b) = try await twoPhones()
        let x = try a.add("x"), y = try a.add("y"), z = try a.add("z")
        try await a.space.sync()
        for id in [x, y, z] { try? await b.space.sync(); try b.store.queueDownload(id: id) }
        try await b.space.sync()

        // Only on B: it doesn't come back, even when A changes it.
        try b.store.delete(id: x)
        try a.store.setBoard(a.store.createBoard(name: "W", color: "#3B82F6"), member: true, entryId: x)
        try await a.space.sync()
        try await b.space.sync()
        XCTAssertNil(try b.entry(x))
        XCTAssertNotNil(try a.entry(x))

        // Everywhere: gone from A too, although A has the content.
        try b.store.delete(id: y, everywhere: true)
        try await b.space.sync()
        XCTAssertNil(try b.sql("SELECT id FROM entries WHERE id = ?", [y]) as String?)
        try await a.space.sync()
        XCTAssertNil(try a.sql("SELECT id FROM entries WHERE id = ?", [y]) as String?)

        // Expired in the cloud: whoever has the content keeps it as a local entry…
        try await server("select app.tombstone_entries(array['\(z)']::uuid[])")
        try await a.space.sync()
        try await b.space.sync()
        for p in [a, b] {
            let kept = try XCTUnwrap(p.store.search(SearchQuery(text: "z")).first)
            XCTAssertEqual(kept.syncStatus, .localOnly)
            XCTAssertNotEqual(kept.id, z)
            XCTAssertTrue(kept.fromThisDevice)
        }
        // …which can be sent again.
        let again = try XCTUnwrap(b.store.search(SearchQuery(text: "z")).first)
        try b.store.queueUpload(id: again.id)
        try await b.space.sync()
        try await a.space.sync()
        let merged = try a.store.search(SearchQuery(text: "z"))
        XCTAssertEqual(merged.map(\.id), [again.id]) // and A's copy joins it
        XCTAssertEqual(merged.first?.syncStatus, .synced)
        XCTAssertEqual(try a.store.clipSource(id: again.id)?.textContent, "z")
    }

    func testTheSameContentOnTwoDevicesBecomesOneEntry() async throws {
        let (a, b) = try await twoPhones()
        let mine = try b.add("same", send: false)
        let board = try b.store.createBoard(name: "B's", color: "#EC4899")
        try b.store.setBoard(board, member: true, entryId: mine)
        let id = try a.add("same")
        try await a.space.sync()
        try await b.space.sync()
        XCTAssertEqual(try b.store.recentEntries().map(\.id), [id])
        XCTAssertEqual(try b.store.clipSource(id: id)?.textContent, "same")
        try await a.space.sync()
        XCTAssertEqual(try a.entry(id)?.boardIds, [board]) // B's board went up with it
        XCTAssertEqual(try a.store.boards().map(\.name), ["B's"])
    }

    // MARK: - Boards

    func testBoardChangesTravel() async throws {
        let (a, b) = try await twoPhones()
        let e = try a.add("e"), f = try a.add("f")
        let work = try a.store.createBoard(name: "Work", color: "#3B82F6")
        try a.store.setBoard(work, member: true, entryId: e)
        try await a.space.sync()
        try await b.space.sync()

        // B renames it and adds an entry it hasn't even downloaded.
        try b.store.updateBoard(id: work, name: "Office", color: "#22C55E")
        try b.store.setBoard(work, member: true, entryId: f)
        try await b.space.sync()
        try await a.space.sync()
        XCTAssertEqual(try a.store.boards().map { "\($0.name) \($0.color) \($0.entryCount)" }, ["Office #22C55E 2"])
        XCTAssertEqual(try a.sql("SELECT count(*) FROM entries WHERE dirty = 1"), 0)
        XCTAssertEqual(try a.sql("SELECT count(*) FROM boards WHERE dirty = 1"), 0)

        // Both change it before syncing: the change that hasn't gone up wins where it was made.
        try a.store.setBoard(work, member: false, entryId: e)
        try b.store.updateBoard(id: work, name: "B's name", color: "#22C55E")
        try await b.space.sync()
        try await a.space.sync()
        try await b.space.sync()
        for p in [a, b] {
            XCTAssertEqual(try p.store.boards().map(\.name), ["B's name"])
            XCTAssertEqual(try p.entry(e)?.boardIds, [])
            XCTAssertEqual(try p.entry(f)?.boardIds, [work])
        }

        try a.store.deleteBoard(id: work)
        try await a.space.sync()
        XCTAssertEqual(try a.sql("SELECT count(*) FROM boards"), 0)
        try await b.space.sync()
        XCTAssertEqual(try b.store.boards(), [])
        XCTAssertEqual(try b.store.recentEntries().count, 2)
        XCTAssertEqual(try b.sql("SELECT count(*) FROM entries WHERE dirty = 1"), 0)
    }

    // MARK: - Staying in sync

    func testNothingIsSentAgainWithoutChanges() async throws {
        let (a, b) = try await twoPhones()
        let e = try a.add("e")
        try a.store.setBoard(a.store.createBoard(name: "W", color: "#3B82F6"), member: true, entryId: e)
        for _ in 0..<2 { try await a.space.sync(); try await b.space.sync() }
        let before = try await server("select last_value from server_seq")
        for _ in 0..<2 { try await a.space.sync(); try await b.space.sync() }
        let after = try await server("select last_value from server_seq")
        XCTAssertEqual(before, after)
    }

    func testLastUseTravelsAtMostHourly() async throws {
        let (a, b) = try await twoPhones()
        let e = try a.add("e")
        let hour: Int64 = 3_600_000, now = nowMs()
        try a.exec("UPDATE entries SET last_used_at = ?, created_at = ?", [now - 5 * hour, now - 5 * hour])
        try await a.space.sync()
        try await b.space.sync()
        try b.exec("UPDATE entries SET last_used_at = ?", [now - 5 * hour + hour / 2])
        try await b.space.sync()
        try await a.space.sync()
        XCTAssertEqual(try a.entry(e)?.lastUsedAt, now - 5 * hour)
        try b.exec("UPDATE entries SET last_used_at = ?", [now - hour])
        try await b.space.sync()
        try await a.space.sync()
        XCTAssertEqual(try a.entry(e)?.lastUsedAt, now - hour)
    }

    func testLocalRetentionLeavesTheCloudAloneAndReuseBringsItBack() async throws {
        let (a, b) = try await twoPhones()
        let e = try a.add("old"), now = nowMs(), day = Retention.dayMs
        try a.exec("UPDATE entries SET last_used_at = ?, created_at = ?", [now - 40 * day, now - 40 * day])
        try await a.space.sync()
        XCTAssertEqual(try a.store.purgeExpired(), 1)
        try await a.space.sync()
        XCTAssertNil(try a.entry(e))
        try await b.space.sync()
        XCTAssertNotNil(try b.entry(e))
        try b.store.touch(id: e)
        try await b.space.sync()
        try await a.space.sync()
        XCTAssertEqual(try a.entry(e)?.syncStatus, .remoteOnly)
    }

    func testManyEntriesAndPaging() async throws {
        let (a, b) = try await twoPhones()
        for i in 0..<1030 { try a.add("entry \(i)") } // more than one page of the API
        try await a.space.sync()
        try await b.space.sync()
        XCTAssertEqual(try b.store.recentEntries(limit: 5000).count, 1030)
    }

    func testDeletionsMissedDuringALongAbsence() async throws {
        let (a, b) = try await twoPhones()
        let kept = try a.add("kept"), gone = try a.add("gone")
        try await a.space.sync()
        try await b.space.sync()
        try await server("delete from entries where id = '\(gone)'") // tombstone already purged
        try await b.space.sync()
        XCTAssertNotNil(try b.entry(gone)) // nothing tells b yet
        try b.exec("UPDATE sync_state SET value = ? WHERE key = 'last_pull_at'", [String(nowMs() - 85 * Retention.dayMs)])
        try await b.space.sync()
        XCTAssertEqual(try b.store.recentEntries().map(\.id), [kept])
    }

    func testARejectedEntryDoesNotBlockTheOthers() async throws {
        let (a, _) = try await twoPhones()
        let lost = try a.addFile(Data("x".utf8), .file, name: "x.bin", mime: "application/octet-stream", ext: "bin")
        try FileManager.default.removeItem(at: XCTUnwrap(a.store.mediaURL("media/\(lost).bin")))
        let fine = try a.add("fine")
        try await a.space.sync()
        XCTAssertEqual(try a.entry(lost)?.syncStatus, .localOnly)
        XCTAssertNotNil(try a.entry(lost)?.syncError)
        XCTAssertEqual(try a.entry(fine)?.syncStatus, .synced)
    }

    func testRealtimeTellsTheOtherDevice() async throws {
        let (a, b) = try await twoPhones()
        let notices = try await b.space.remoteChanges()
        var it = notices.makeAsyncIterator()
        await it.next() // joined the channel
        try a.add("ping")
        async let sent: Void = a.space.sync()
        let timeout = Task { try await Task.sleep(for: .seconds(5)); XCTFail("no notice") }
        await it.next()
        timeout.cancel()
        try await sent
    }

    // MARK: - Leaving

    func testARemovedDeviceIsLockedOut() async throws {
        let (a, b) = try await twoPhones()
        let e = try a.add("before")
        try await a.space.sync()
        try await b.space.sync()
        try await a.space.remove(deviceId: b.store.deviceId)
        XCTAssertEqual(try a.store.devices().map(\.name), ["iPhone A"])
        try a.add("after")
        try await a.space.sync()
        do {
            try await b.space.sync()
            XCTFail("should be locked out")
        } catch { XCTAssertEqual(error as? CloudError, .notAuthorized) }
        XCTAssertEqual(try b.store.recentEntries().map(\.id), [e])
        let api = SupabaseAPI(project: project, token: b.credentials.load()?.token, session: .shared)
        let rows: [CloudSync.EntryHead] = try await api.select("entries", [("select", "*")])
        XCTAssertEqual(rows.count, 0)
        await assertFails("removed from the space") { try await api.collectGarbage() }
    }

    func testLeavingAndJoiningAgain() async throws {
        let (a, b) = try await twoPhones()
        let mine = try b.add("mine"), theirs = try a.add("theirs"), preview = try a.add("preview")
        let board = try b.store.createBoard(name: "W", color: "#3B82F6")
        try b.store.setBoard(board, member: true, entryId: mine)
        try await a.space.sync()
        try await b.space.sync()
        try b.store.queueDownload(id: theirs)
        try await b.space.sync()
        try b.store.setAutoUpload(true)

        let told = try await b.space.disconnect()
        XCTAssertTrue(told)
        let left = try b.store.recentEntries()
        XCTAssertEqual(Set(left.map(\.previewText)), ["mine", "theirs"]) // not the preview-only one
        XCTAssertTrue(left.allSatisfy { $0.syncStatus == .localOnly && $0.fromThisDevice })
        XCTAssertEqual(try b.store.boards().map(\.entryCount), [1])
        XCTAssertEqual(try b.store.devices().count, 1)
        XCTAssertFalse(try b.store.autoUpload())
        XCTAssertNil(try b.sql("PRAGMA foreign_key_check") as String?)
        await assertFails("isn't connected") { try await b.space.sync() }

        try await pair(b, with: a)
        try await b.space.sync()
        XCTAssertEqual(Set(try b.store.recentEntries().map(\.id)), [mine, theirs, preview]) // merged, not doubled
        XCTAssertEqual(try b.store.boards().map(\.id), [board])
        XCTAssertEqual(try b.entry(mine)?.boardIds, [board])
        let count = try await server("select count(*)::int as n from entries")
        XCTAssertEqual(count, #"[{"n":3}]"#)
    }

    func testReinstallKeepsTheSpace() async throws {
        let (a, b) = try await twoPhones()
        let e = try a.add("e")
        try await a.space.sync()
        // The Keychain survives deleting the app; the database doesn't.
        let fresh = try phone("iPad B", platform: "ipados")
        fresh.credentials.save(try XCTUnwrap(b.credentials.load()))
        try await fresh.space.start()
        try await fresh.space.sync()
        XCTAssertEqual(try fresh.store.recentEntries().map(\.id), [e])
        XCTAssertEqual(try fresh.store.deviceId, try b.store.deviceId)
        try fresh.add("from the new install")
        try await fresh.space.sync()

        // A backup restored on another device has the database but not the Keychain.
        b.credentials.delete()
        try await b.space.start()
        let status = try await b.space.status()
        XCTAssertFalse(status.isConnected)
        XCTAssertNil(try b.sql("SELECT value FROM sync_state WHERE key = 'space'") as String?)
    }
}
