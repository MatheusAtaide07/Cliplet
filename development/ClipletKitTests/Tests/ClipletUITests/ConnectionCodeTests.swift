import ClipletCloud
import CoreImage
import XCTest
@testable import ClipletUI

/// The QR code that connects a phone: made by the Mac app, read by the iOS one.
final class ConnectionCodeTests: XCTestCase {
    private let key = "sb_secret_" + String(repeating: "aZ9_-", count: 8)

    /// Drawn and read back from the picture, with the longest keys too (the legacy ones, over 200 characters).
    func testReadingTheCode() throws {
        let legacy = "eyJhbGciOiJIUzI1NiJ9.eyJyb2xlIjoic2VydmljZV9yb2xlIn0." + String(repeating: "x", count: 160)
        for key in [key, legacy] {
            let config = try CloudConfig(url: "https://abcd1234.supabase.co", key: key)
            let image = try XCTUnwrap(QRCode.image(config.connectionCode()))
            let big = CIImage(cgImage: image).samplingNearest().transformed(by: .init(scaleX: 6, y: 6))
            let detector = try XCTUnwrap(CIDetector(ofType: CIDetectorTypeQRCode, context: nil))
            let text = try XCTUnwrap((detector.features(in: big).first as? CIQRCodeFeature)?.messageString)
            XCTAssertEqual(try CloudConfig(connectionCode: text), config)
        }
    }

    /// What another app would show of it doesn't give the key away at a glance.
    func testTheKeyIsNotReadable() throws {
        let code = try CloudConfig(url: "https://abcd1234.supabase.co", key: key).connectionCode()
        XCTAssertTrue(code.hasPrefix("cliplet:connect?v=1&d="))
        XCTAssertFalse(code.contains("sb_secret"))
        XCTAssertNotNil(URL(string: code))
    }

    func testOtherCodes() throws {
        func code(_ json: String) -> String { "cliplet:connect?v=1&d=" + Data(json.utf8).base64EncodedString() }
        for text in ["", "https://example.com", "sb_secret_abc", "cliplet:connect?v=1&d=", "cliplet:connect?v=1&d=%%%",
                     "cliplet:connect?v=0&d=e30", "cliplet:connect?v=x", code("{}"), code(#"{"url":"https://a.supabase.co"}"#)] {
            XCTAssertThrowsError(try CloudConfig(connectionCode: text), text) { XCTAssertEqual($0 as? CloudConfig.InvalidCode, .notCliplet) }
        }
        XCTAssertThrowsError(try CloudConfig(connectionCode: "cliplet:connect?v=2&d=abc")) {
            XCTAssertEqual($0 as? CloudConfig.InvalidCode, .newerVersion)
        }
        // The same checks as for what is typed.
        XCTAssertThrowsError(try CloudConfig(connectionCode: code(#"{"url":"http://evil.example","key":"k"}"#))) {
            XCTAssertEqual($0 as? CloudConfig.Invalid, .notHTTPS)
        }
        XCTAssertThrowsError(try CloudConfig(connectionCode: code(#"{"url":"https://a.supabase.co","key":"sb_publishable_x"}"#))) {
            XCTAssertEqual($0 as? CloudConfig.Invalid, .publishableKey)
        }
    }
}
