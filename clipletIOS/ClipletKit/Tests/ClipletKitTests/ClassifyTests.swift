import XCTest
@testable import ClipletKit

/// The cases from clipletLinux/crates/core/src/classify.rs, so both platforms classify alike.
final class ClassifyTests: XCTestCase {
    private func kind(_ t: String) -> Kind { Classify.classifyText(t).kind }

    func testColors() {
        for c in ["#fff", "#FF0000", "#ff000080", "rgb(1,2,3)", "rgba(0, 0, 0, 0.5)",
                  "hsl(120, 100%, 50%)", "hsla(120 100% 50% / 0.3)", "red", " RebeccaPurple \n"] {
            XCTAssertEqual(kind(c), .color, c)
        }
        XCTAssertEqual(Classify.classifyText("#f00").preview, "#ff0000")
        XCTAssertEqual(Classify.classifyText("red").preview, "#ff0000")
    }

    func testColorValues() {
        XCTAssertEqual(CSSColor.parse("#ff000080")?.hex, "#ff000080")
        XCTAssertEqual(CSSColor.parse("#0f08")?.hex, "#00ff0088")
        XCTAssertEqual(CSSColor.parse("rgb(255, 87, 51)")?.hex, "#ff5733")
        XCTAssertEqual(CSSColor.parse("rgb(100%, 0%, 0%)")?.hex, "#ff0000")
        XCTAssertEqual(CSSColor.parse("hsl(120, 100%, 50%)")?.hex, "#00ff00")
        XCTAssertEqual(CSSColor.parse("hsl(0.5turn 100% 50%)")?.hex, "#00ffff")
        XCTAssertEqual(CSSColor.parse("hwb(0 0% 0%)")?.hex, "#ff0000")
        XCTAssertEqual(CSSColor.parse("RebeccaPurple")?.hex, "#663399")
        XCTAssertEqual(CSSColor.parse("transparent")?.hex, "#00000000")
    }

    func testNotColors() {
        for t in ["bad", "cafe", "add", "hello", "#ggg", "red car", "rgb(1,2", "#ff0000 and more"] {
            XCTAssertNotEqual(kind(t), .color, t)
        }
    }

    func testLinks() {
        XCTAssertEqual(kind("https://example.com"), .link)
        XCTAssertEqual(kind("  http://example.com/a?b=c  "), .link)
        XCTAssertEqual(kind("see https://example.com"), .text)
        XCTAssertEqual(kind("file:///etc/hosts"), .text)
        XCTAssertEqual(kind("https://"), .text)
    }

    func testTextAndPreview() {
        XCTAssertEqual(kind("hello world"), .text)
        let long = String(repeating: "a ", count: 500)
        XCTAssertEqual(Classify.classifyText(long).preview.count, Classify.previewChars)
        XCTAssertEqual(Classify.previewOf("  a\n\n b  "), "a b")
    }

    func testMimeAndExt() {
        XCTAssertTrue(Classify.isImageExt("PNG"))
        XCTAssertFalse(Classify.isImageExt("pdf"))
        XCTAssertEqual(Classify.extForMime("image/png"), "png")
        XCTAssertEqual(Classify.extForMime("text/plain;charset=utf-8"), "txt")
        XCTAssertEqual(Classify.extForMime("x-weird/thing"), "bin")
        XCTAssertEqual(Classify.mimeForExt("JPEG"), "image/jpeg")
        XCTAssertEqual(Classify.mimeForExt("pdf"), "application/pdf")
        XCTAssertEqual(Classify.mimeForExt("xyz"), "application/octet-stream")
        XCTAssertEqual(Classify.storedExt("PDF"), "pdf")
        XCTAssertEqual(Classify.storedExt("tar.gz"), "bin")
        XCTAssertEqual(Classify.storedExt(nil), "bin")
    }

    func testSha256MatchesLinux() {
        XCTAssertEqual(ContentHasher.hash(text: "abc"),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        var h = ContentHasher()
        h.update(Data("a".utf8))
        h.update(Data("bc".utf8))
        XCTAssertEqual(h.finish(), ContentHasher.hash(text: "abc"))
    }

    func testUUIDv7() {
        let a = UUIDv7.generate(now: Date(timeIntervalSince1970: 1_700_000_000))
        let b = UUIDv7.generate(now: Date(timeIntervalSince1970: 1_700_000_001))
        XCTAssertEqual(a, a.lowercased())
        XCTAssertEqual(a.count, 36)
        let chars = Array(a)
        XCTAssertEqual(chars[14], "7") // version
        XCTAssertTrue("89ab".contains(chars[19])) // variant
        XCTAssertLessThan(a, b) // time-ordered
        XCTAssertTrue(a.hasPrefix("018bcfe5-6800")) // 1_700_000_000_000 ms = 0x018bcfe56800
    }

    func testMediaPathGuard() {
        XCTAssertTrue(Paths.isMediaPath("media/a.png"))
        XCTAssertFalse(Paths.isMediaPath("media/../etc/passwd"))
        XCTAssertFalse(Paths.isMediaPath("/etc/passwd"))
        XCTAssertFalse(Paths.isMediaPath("media/"))
        XCTAssertFalse(Paths.isMediaPath("media"))
        XCTAssertFalse(Paths.isMediaPath("other/a.png"))
    }
}
