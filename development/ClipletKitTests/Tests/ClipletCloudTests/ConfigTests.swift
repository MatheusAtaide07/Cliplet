import XCTest
@testable import ClipletCloud

final class ConfigTests: XCTestCase {
    /// The cases of clipletLinux/crates/sync/src/config.rs, and the key.
    func testConfig() throws {
        func ok(_ url: String, _ expected: String, line: UInt = #line) {
            XCTAssertEqual(try CloudConfig(url: url, key: "sb_secret_x").url, expected, line: line)
        }
        ok(" https://abcd.supabase.co/ ", "https://abcd.supabase.co")
        ok("abcd.supabase.co", "https://abcd.supabase.co")
        ok("http://127.0.0.1:54321", "http://127.0.0.1:54321")
        func bad(_ url: String, _ key: String, _ expected: CloudConfig.Invalid, line: UInt = #line) {
            XCTAssertThrowsError(try CloudConfig(url: url, key: key), line: line) {
                XCTAssertEqual($0 as? CloudConfig.Invalid, expected, line: line)
            }
        }
        let url = "https://abcd.supabase.co"
        bad("", "k", .url)
        bad("http://abcd.supabase.co", "k", .notHTTPS)
        bad("ftp://abcd.supabase.co", "k", .notHTTPS)
        bad("https://u:p@abcd.supabase.co", "k", .url)
        bad(url + "/rest/v1", "k", .extraPath)
        bad(url + "/?a=1", "k", .extraPath)
        bad(url, " \n", .noKey)
        bad(url, "two words", .noKey)
        bad(url, "sb_publishable_x", .publishableKey)
        func jwt(_ role: String) -> String {
            "eyJhbGciOiJIUzI1NiJ9." + Data(#"{"role":"\#(role)"}"#.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "") + ".sig"
        }
        bad(url, jwt("anon"), .publishableKey)
        XCTAssertEqual(try CloudConfig(url: url, key: jwt("service_role") + "\n").key, jwt("service_role"))
        XCTAssertFalse("\(try CloudConfig(url: url, key: "sb_secret_x"))".contains("sb_secret_x"))
    }

    /// The cases of `classifies_error_responses` in clipletLinux/crates/sync/src/supabase.rs.
    func testErrorsAreSorted() {
        func kind(_ status: Int, _ body: String, _ what: SupabaseAPI.What) -> String {
            switch SupabaseAPI.classify(status, Data(body.utf8), what) {
            case .unreachable: "network"
            case .auth: "auth"
            case .setup: "setup"
            case .rejected: "rejected"
            case .notConnected: "?"
            }
        }
        let denied = #"{"code":"42501","message":"permission denied for table cliplet_entries"}"#
        XCTAssertEqual(kind(404, #"{"code":"PGRST205","message":"Could not find the table"}"#, .rest), "setup")
        XCTAssertEqual(kind(401, denied, .rest), "auth")
        XCTAssertEqual(kind(403, denied, .rest), "auth")
        XCTAssertEqual(kind(401, #"{"message":"Invalid API key"}"#, .rest), "auth")
        XCTAssertEqual(kind(503, "", .rest), "network")
        XCTAssertEqual(kind(429, "", .object), "network")
        XCTAssertEqual(kind(400, #"{"code":"23514","message":"new row violates check constraint"}"#, .rest), "rejected")
        let noBucket = #"{"statusCode":"404","error":"Bucket not found","message":"Bucket not found"}"#
        XCTAssertEqual(kind(400, noBucket, .bucket), "setup")
        XCTAssertEqual(kind(400, noBucket, .object), "setup")
        XCTAssertEqual(kind(400, #"{"statusCode":"404","error":"not_found","message":"Object not found"}"#, .object), "rejected")
        XCTAssertEqual(kind(413, #"{"message":"Payload too large"}"#, .object), "rejected")
        XCTAssertTrue(SupabaseAPI.isNotFound("Object not found (HTTP 400)"))
    }

    func testFileNamesAreBuiltFromTheId() {
        let id = "0190f0aa-0000-7000-8000-000000000001"
        XCTAssertEqual(SyncEngine.objectName(id, "media/x.png"), "\(id).png")
        XCTAssertEqual(SyncEngine.objectName(id, "media/x"), id)
        XCTAssertEqual(SyncEngine.objectName(id, "media/x.p n g"), id)
        XCTAssertEqual(SyncEngine.localName(id, "\(id).png"), "media/\(id).png")
        XCTAssertEqual(SyncEngine.localName("../../etc", "a.sh"), "media/etc.sh")
        XCTAssertEqual(SyncEngine.localName(id, "../evil/x"), "media/\(id)")
    }
}
