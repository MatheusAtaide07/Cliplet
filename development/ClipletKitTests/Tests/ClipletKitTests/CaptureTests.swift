import GRDB
import UniformTypeIdentifiers
import XCTest
@testable import ClipletKit
#if canImport(UIKit)
import UIKit
private typealias PlatformImage = UIImage
#else
import AppKit
private typealias PlatformImage = NSImage
#endif

/// The ways other apps hand over what they share. `NSItemProvider(item:typeIdentifier:)` with an
/// object is the tricky one: its data is a keyed archive of the object, not the content.
final class CaptureTests: XCTestCase {
    private var dir: URL!
    private var store: Store!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cliplet-capture-\(UUIDv7.generate())")
        store = try Store(writer: ClipletDatabase.openInMemory(), dataDir: dir, device: DeviceInfo(name: "t", platform: "ios"))
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    /// Shares one item and returns the entry it became.
    private func share(_ p: NSItemProvider, line: UInt = #line) async throws -> EntrySummary? {
        for old in try store.search(SearchQuery()) { try store.delete(id: old.id) }
        let item = NSExtensionItem()
        item.attachments = [p]
        let result = await Capture(store: store, source: .shareSheet).ingest(extensionItems: [item])
        XCTAssertEqual(result.failures, [], line: line)
        return try store.search(SearchQuery()).first
    }

    private func sharedText(_ p: NSItemProvider, line: UInt = #line) async throws -> String? {
        guard let entry = try await share(p, line: line) else { return nil }
        return try store.clipSource(id: entry.id)?.textContent
    }

    func testTextSharedAsAnObject() async throws {
        for (i, type) in [UTType.plainText, .text, .utf8PlainText].enumerated() {
            let text = "Olá do iPhone 👋 \(i)"
            let shared = try await sharedText(NSItemProvider(item: text as NSString, typeIdentifier: type.identifier))
            XCTAssertEqual(shared, text)
        }
        let plain = try await sharedText(NSItemProvider(object: "plain" as NSString))
        XCTAssertEqual(plain, "plain")
    }

    func testFormattedText() async throws {
        #if canImport(UIKit)
        let font = UIFont.boldSystemFont(ofSize: 12), color = UIColor.red
        #else
        let font = NSFont.boldSystemFont(ofSize: 12), color = NSColor.red
        #endif
        let rich = NSAttributedString(string: "negrito é", attributes: [
            .font: font, .foregroundColor: color, .paragraphStyle: NSParagraphStyle.default,
            .link: URL(string: "https://example.com")!,
        ])
        var shared = try await sharedText(NSItemProvider(item: rich, typeIdentifier: UTType.text.identifier))
        XCTAssertEqual(shared, "negrito é")
        let rtf = try rich.data(from: NSRange(location: 0, length: rich.length),
                                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        shared = try await sharedText(NSItemProvider(item: rtf as NSData, typeIdentifier: UTType.rtf.identifier))
        XCTAssertEqual(shared, "negrito é")
    }

    func testTextInOtherEncodings() async throws {
        let utf16 = try await sharedText(NSItemProvider(item: "ação".data(using: .utf16)! as NSData,
                                                        typeIdentifier: UTType.plainText.identifier))
        XCTAssertEqual(utf16, "ação")
        let latin = try await sharedText(NSItemProvider(item: "é latin".data(using: .windowsCP1252)! as NSData,
                                                        typeIdentifier: UTType.plainText.identifier))
        XCTAssertEqual(latin, "é latin")
    }

    /// An error is shown, and nothing is saved.
    func testUnreadableTextIsRefused() async throws {
        let archive = try NSKeyedArchiver.archivedData(withRootObject: NSDate(), requiringSecureCoding: true)
        for data in [archive, Data([0, 1, 2, 0xFF, 0])] {
            let p = NSItemProvider(item: data as NSData, typeIdentifier: UTType.plainText.identifier)
            let result = await Capture(store: store, source: .shareSheet).ingest(providers: [p])
            XCTAssertEqual(result.failures.count, 1)
            XCTAssertEqual(result.message, "Couldn't save it")
        }
        XCTAssertEqual(try store.search(SearchQuery()).count, 0)
    }

    func testLinksSharedAsAnObject() async throws {
        let url = "https://example.com/a"
        for item in [NSURL(string: url)! as NSSecureCoding, url as NSString] {
            let entry = try await share(NSItemProvider(item: item, typeIdentifier: UTType.url.identifier))
            XCTAssertEqual(entry?.kind, .link)
            XCTAssertEqual(entry?.previewText, url)
        }
    }

    // MARK: Images

    private var png: Data {
        Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!
    }

    private func assertImage(_ entry: EntrySummary?, line: UInt = #line) throws {
        let entry = try XCTUnwrap(entry, line: line)
        XCTAssertEqual(entry.kind, .image, line: line)
        let data = try Data(contentsOf: XCTUnwrap(entry.filePath.flatMap(store.mediaURL)))
        XCTAssertNotEqual(data.prefix(8), Data("bplist00".utf8), line: line)
        XCTAssertNotNil(PlatformImage(data: data), line: line)
    }

    func testImages() async throws {
        try assertImage(try await share(NSItemProvider(item: png as NSData, typeIdentifier: UTType.png.identifier)))
        let file = dir.appendingPathComponent("shot.png")
        try png.write(to: file)
        try assertImage(try await share(NSItemProvider(contentsOf: file)!))
        for type in [UTType.image, .png] {
            try assertImage(try await share(NSItemProvider(item: file as NSURL, typeIdentifier: type.identifier)))
        }
    }

    #if canImport(UIKit)
    func testImagesSharedAsAnObject() async throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20)).image {
            UIColor.red.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        }
        for type in [UTType.image, .png, .jpeg] {
            let entry = try await share(NSItemProvider(item: image, typeIdentifier: type.identifier))
            try assertImage(entry)
        }
        try assertImage(try await share(NSItemProvider(object: image)))
    }
    #endif
}
