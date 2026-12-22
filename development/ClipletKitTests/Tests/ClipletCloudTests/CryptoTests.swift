import XCTest
@testable import ClipletCloud
@testable import ClipletKit

final class CryptoTests: XCTestCase {
    private let crypto = SpaceCrypto(spaceKey: Data(repeating: 7, count: 32))
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cliplet-crypto-\(UUIDv7.generate())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func testSealAndOpen() throws {
        for plain in [Data(), Data("olá".utf8), Data(count: 65536)] {
            let sealed = try crypto.seal(plain, "a")
            XCTAssertEqual(sealed.count, plain.count + SpaceCrypto.overhead)
            XCTAssertEqual(try crypto.open(sealed, "a"), plain)
            XCTAssertNotEqual(sealed, try crypto.seal(plain, "a"))
        }
        let sealed = try crypto.seal(Data("x".utf8), "entries/1/preview")
        XCTAssertThrowsError(try crypto.open(sealed, "entries/2/preview")) // moved to another row
        XCTAssertThrowsError(try SpaceCrypto(spaceKey: Data(repeating: 8, count: 32)).open(sealed, "entries/1/preview"))
        var changed = sealed
        changed[30] ^= 1
        XCTAssertThrowsError(try crypto.open(changed, "entries/1/preview"))
        XCTAssertThrowsError(try crypto.open(Data(count: 39), "a"))
    }

    func testFiles() throws {
        let plain = dir.appendingPathComponent("p"), sealed = dir.appendingPathComponent("s"), back = dir.appendingPathComponent("b")
        for size in [0, 1, 65535, 65536, 65537, 131072, 200_000] {
            let data = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            try data.write(to: plain)
            try crypto.sealFile(plain, to: sealed, "f")
            try crypto.openFile(sealed, to: back, "f")
            XCTAssertEqual(try Data(contentsOf: back), data, "\(size)")
        }
        // Cut at a chunk boundary, extended, or opened as another entry: refused, nothing left.
        let whole = try Data(contentsOf: sealed)
        for bad in [whole.prefix(24 + 65553), whole.prefix(24), whole.prefix(10), whole + [0]] {
            try Data(bad).write(to: sealed)
            try? FileManager.default.removeItem(at: back)
            XCTAssertThrowsError(try crypto.openFile(sealed, to: back, "f"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: back.path))
        }
        try whole.write(to: sealed)
        XCTAssertThrowsError(try crypto.openFile(sealed, to: back, "g"))
    }

    /// Computed with Python's hmac and hashlib; also in development/supabase/README.md for the other apps.
    func testKeyDerivationVectors() {
        let key = Data(repeating: 7, count: 32)
        XCTAssertEqual(Bytea.hex(Data(SpaceCrypto.derive(key, "cliplet/content/v1"))),
                       "14e421b80009f2ede02798d28e1e86889035a2f59335450db977a7fc7b98ef95")
        XCTAssertEqual(crypto.contentHmac(sha256Hex: ContentHasher.hash(text: "abc")),
                       "e0cdb501b0332c1f4558ac0ab8be55ccc1d9ef364857f45d2f791f1feef9b722")
        XCTAssertEqual(Bytea.hex(RecoveryCode(bytes: key).proof),
                       "4476f08708d14f082d3e85ca23073469a2c793d17b45a1da21759ed00ca5a23a")
    }

    func testRecoveryCode() throws {
        for bytes in [Data(repeating: 0, count: 32), Data(repeating: 255, count: 32), Sodium.random(32)] {
            let code = RecoveryCode(bytes: bytes)
            XCTAssertEqual(code.formatted.split(separator: "-").map(\.count), Array(repeating: 4, count: 13))
            XCTAssertEqual(try RecoveryCode(parsing: code.formatted), code)
            XCTAssertEqual(try RecoveryCode(parsing: " " + code.formatted.lowercased().replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "0", with: "o").replacingOccurrences(of: "1", with: "l")), code)
        }
        for bad in ["", "ABCD", String(repeating: "U", count: 52), String(repeating: "Z", count: 52)] {
            XCTAssertThrowsError(try RecoveryCode(parsing: bad), bad)
        }
        let key = Sodium.random(32), code = RecoveryCode.generate(), wrapped = try code.wrap(spaceKey: key)
        XCTAssertEqual(try code.unwrap(wrapped), key)
        XCTAssertThrowsError(try RecoveryCode.generate().unwrap(wrapped))
        var greedy = wrapped
        greedy.kdf.m_kib = 64 << 20
        XCTAssertThrowsError(try code.unwrap(greedy))
    }

    func testProjectConfig() throws {
        let ok = try ProjectConfig(url: " abc.supabase.co/rest/v1/ ", apiKey: "sb_publishable_x\n")
        XCTAssertEqual(ok.url.absoluteString, "https://abc.supabase.co")
        XCTAssertEqual(ok.apiKey, "sb_publishable_x")
        XCTAssertNoThrow(try ProjectConfig(url: "http://127.0.0.1:54321", apiKey: "k"))
        func check(_ url: String, _ key: String, _ expected: ProjectConfig.Invalid, line: UInt = #line) {
            XCTAssertThrowsError(try ProjectConfig(url: url, apiKey: key), line: line) {
                XCTAssertEqual($0 as? ProjectConfig.Invalid, expected, line: line)
            }
        }
        check("http://abc.supabase.co", "k", .notHTTPS)
        check("ftp://abc.supabase.co", "k", .notHTTPS)
        check("", "k", .url)
        check("https://user:pw@abc.supabase.co", "k", .url)
        check("abc.supabase.co", " ", .noKey)
        check("abc.supabase.co", "sb_secret_x", .secretKey)
        let service = "e30." + Data(#"{"role":"service_role"}"#.utf8).base64URL + ".x"
        check("abc.supabase.co", service, .secretKey)
    }

    func testPairingPayload() throws {
        let project = try ProjectConfig(url: "https://abc.supabase.co", apiKey: "k")
        let p = PairingPayload(project: project, code: Sodium.random(32).base64URL, spaceKey: Sodium.random(32))
        XCTAssertEqual(try PairingPayload(parsing: p.text), p)
        XCTAssertThrowsError(try PairingPayload(parsing: "https://example.com"))
        XCTAssertThrowsError(try PairingPayload(parsing: String(p.text.dropLast(10))))
    }

    func testTimestamps() throws {
        XCTAssertEqual(Timestamp.parse("2026-12-22T16:14:28+00:00"), 1_797_956_068_000)
        XCTAssertEqual(Timestamp.parse("2026-12-22T16:14:28.7+00:00"), 1_797_956_068_700)
        XCTAssertEqual(Timestamp.parse("2026-12-22T16:14:28.776543+00:00"), 1_797_956_068_776)
        XCTAssertEqual(Timestamp.parse("2026-12-22T13:14:28.776-03:00"), 1_797_956_068_776)
        XCTAssertNil(Timestamp.parse("yesterday"))
        for ms: Int64 in [0, 1, 1_797_956_068_776, 1_797_956_068_999] {
            let json = try JSONEncoder().encode([Timestamp(ms: ms)])
            XCTAssertEqual(try JSONDecoder().decode([Timestamp].self, from: json)[0].ms, ms)
        }
    }

    func testBytea() throws {
        let json = try JSONEncoder().encode([Bytea(Data([0, 15, 255]))])
        XCTAssertEqual(String(decoding: json, as: UTF8.self), #"["\\x000fff"]"#)
        XCTAssertEqual(try JSONDecoder().decode([Bytea].self, from: json)[0].data, Data([0, 15, 255]))
        XCTAssertThrowsError(try JSONDecoder().decode([Bytea].self, from: Data(#"["\\x0g"]"#.utf8)))
    }
}

private extension Bytea {
    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}
