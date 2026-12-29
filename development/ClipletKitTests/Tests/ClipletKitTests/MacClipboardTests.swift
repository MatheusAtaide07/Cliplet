#if os(macOS)
import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import ClipletKit

/// Capturing on the Mac, on clipboards of the tests' own: yours isn't touched.
@MainActor
final class MacClipboardTests: XCTestCase {
    private var dir: URL!
    private var store: Store!
    private var clipboard: NSPasteboard!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cliplet-mac-\(UUIDv7.generate())")
        store = try Store(writer: ClipletDatabase.openInMemory(), dataDir: dir, device: DeviceInfo(name: "t", platform: "macos"))
        clipboard = NSPasteboard.withUniqueName()
    }

    override func tearDown() async throws {
        clipboard.releaseGlobally()
        try? FileManager.default.removeItem(at: dir)
    }

    private func ingest(_ contents: MacClipboard.Contents?) throws {
        guard let contents else { return }
        for item in try MacClipboard.items(from: contents, store: store) { _ = try store.ingest(item, source: .clipboard) }
    }

    /// Saves what is on the clipboard and returns the whole history.
    private func capture() throws -> [EntrySummary] {
        try ingest(MacClipboard.read(clipboard))
        return try store.recentEntries()
    }

    private func copy(_ write: (NSPasteboard) -> Void) {
        clipboard.clearContents()
        write(clipboard)
    }

    private func file(_ name: String, _ data: Data) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func image(_ type: NSBitmapImageRep.FileType) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: type, properties: [:])!
    }

    func testTextLinksAndColors() throws {
        for (text, kind) in [("Olá 👋", Kind.text), ("https://example.com/a", .link), ("#ff5733", .color)] {
            copy { $0.setString(text, forType: .string) }
            let entry = try XCTUnwrap(capture().first { $0.previewText == text })
            XCTAssertEqual(entry.kind, kind)
        }
        copy { $0.setString("  \n", forType: .string) }
        XCTAssertEqual(try capture().count, 3)
    }

    func testPasswordsAreSkipped() throws {
        for type in MacClipboard.privateTypes {
            copy {
                $0.setString("hunter2", forType: .string)
                $0.setString("", forType: .init(type))
            }
            XCTAssertNil(MacClipboard.read(clipboard), type)
        }
        // Marked on one of several items
        let marked = NSPasteboardItem(), plain = NSPasteboardItem()
        plain.setString("user", forType: .string)
        marked.setString("hunter2", forType: .string)
        marked.setString("", forType: .init("org.nspasteboard.ConcealedType"))
        copy { $0.writeObjects([plain, marked]) }
        XCTAssertNil(MacClipboard.read(clipboard))
        XCTAssertEqual(try capture().count, 0)
    }

    func testImages() throws {
        let png = image(.png)
        copy {
            $0.setData(self.image(.tiff), forType: .tiff)
            $0.setData(png, forType: .png)
        }
        var entries = try capture()
        XCTAssertEqual(entries.map(\.kind), [.image])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.mediaURL(entries[0].filePath!))), png) // as it was
        try store.delete(id: entries[0].id)

        copy { $0.setData(self.image(.tiff), forType: .tiff) }
        entries = try capture()
        XCTAssertEqual(entries.map(\.mimeType), ["image/png"])

        // Text with a picture of itself, as Office apps copy it
        copy {
            $0.setData(png, forType: .png)
            $0.setString("cells", forType: .string)
        }
        XCTAssertEqual(MacClipboard.read(clipboard), .text("cells"))
    }

    func testFiles() throws {
        let doc = try file("Relatório final.pdf", Data("%PDF-1".utf8)), photo = try file("photo.png", image(.png))
        let empty = try file("empty.txt", Data())
        copy { $0.writeObjects([doc, photo, empty, self.dir, self.dir.appendingPathComponent("gone.txt")].map { $0 as NSURL }) }
        let entries = try capture()
        XCTAssertEqual(Set(entries.map(\.fileName)), ["Relatório final.pdf", "photo.png"])
        XCTAssertEqual(entries.first { $0.fileName == "photo.png" }?.kind, .image)
        XCTAssertEqual(entries.first { $0.fileName != "photo.png" }?.kind, .file)

        let big = try file("big.bin", Data([1]))
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(MacClipboard.maxFileSize + 1)) // takes no space
        try handle.close()
        copy { $0.writeObjects([big as NSURL]) }
        XCTAssertEqual(try capture().count, 2)
    }

    func testOtherTypes() throws {
        copy { $0.setData(Data("%PDF-1".utf8), forType: .pdf) }
        XCTAssertEqual(try capture().map(\.mimeType), ["application/pdf"])
        copy { $0.setData(Data([1, 2]), forType: .init("com.example.private-stuff")) }
        XCTAssertNil(MacClipboard.read(clipboard))
    }

    func testCopyingSeveral() throws {
        func put(_ entries: [EntrySummary]) throws {
            try MacClipboard.put(entries.map { try XCTUnwrap(store.clipSource(id: $0.id)) }, store: store, on: clipboard)
        }
        for name in ["one", "two"] { // two files with the same name
            let folder = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let doc = folder.appendingPathComponent("doc.pdf")
            try Data("%PDF-\(name)".utf8).write(to: doc)
            copy { $0.writeObjects([doc as NSURL]) }
            _ = try capture()
        }
        copy { $0.setData(self.image(.png), forType: .png) }
        _ = try capture()
        for text in ["first", "https://example.com"] {
            copy { $0.setString(text, forType: .string) }
            _ = try capture()
        }
        let all = try store.recentEntries()
        let texts = try ["first", "https://example.com"].map { text in try XCTUnwrap(all.first { $0.previewText == text }) }
        let files = all.filter { $0.kind == .file }, picture = try XCTUnwrap(all.first { $0.kind == .image })

        try put(texts)
        XCTAssertEqual(MacClipboard.read(clipboard), .text("first\nhttps://example.com"))
        try put(texts.reversed())
        XCTAssertEqual(MacClipboard.read(clipboard), .text("https://example.com\nfirst"))

        try put([files[0], picture, files[1]])
        guard case .files(let urls) = MacClipboard.read(clipboard) else { return XCTFail("no files") }
        XCTAssertEqual(urls.map(\.lastPathComponent), ["doc.pdf", "Image 2.png", "doc.pdf"])
        XCTAssertNotEqual(try Data(contentsOf: urls[0]), try Data(contentsOf: urls[2]))

        try put([texts[0], picture, texts[1]])
        XCTAssertEqual(clipboard.string(forType: .string), "first\nhttps://example.com")
        let view = NSTextView()
        view.importsGraphics = true
        XCTAssertTrue(view.readSelection(from: clipboard))
        XCTAssertEqual(view.string, "first\n\u{fffc}\nhttps://example.com")
    }

    /// Putting an entry back and capturing it again finds the same entry.
    func testCopyingAnEntryBack() throws {
        let doc = try file("Relatório final.pdf", Data("%PDF-1".utf8))
        copy { $0.setString("some text", forType: .string) }
        _ = try capture()
        copy { $0.setData(self.image(.png), forType: .png) }
        _ = try capture()
        copy { $0.writeObjects([doc as NSURL]) }
        let entries = try capture()
        XCTAssertEqual(entries.count, 3)
        for entry in entries {
            try MacClipboard.put(XCTUnwrap(store.clipSource(id: entry.id)), store: store, on: clipboard)
            if entry.kind == .file, case .files(let urls) = MacClipboard.read(clipboard) {
                XCTAssertEqual(urls.map(\.lastPathComponent), ["Relatório final.pdf"])
            }
            XCTAssertEqual(try capture().count, 3)
        }
    }

    func testWatcher() throws {
        var seen: [MacClipboard.Contents] = [], first: [Bool] = []
        copy { $0.setString("before", forType: .string) }
        let watcher = MacClipboardWatcher(clipboard) { seen.append($0); first.append($1) }
        for _ in 0..<4 { watcher.check() }
        XCTAssertEqual(seen, [.text("before")]) // once
        copy { $0.setString("after", forType: .string) }
        for _ in 0..<4 { watcher.check() }
        XCTAssertEqual(seen, [.text("before"), .text("after")])
        XCTAssertEqual(first, [true, false])

        // Noticed before the app that copies it says it is a password
        copy { $0.setString("hunter2", forType: .string) }
        watcher.check()
        clipboard.setString("", forType: .init("org.nspasteboard.ConcealedType"))
        for _ in 0..<4 { watcher.check() }

        copy { $0.setString("ours", forType: .string) }
        watcher.skipCurrent()
        for _ in 0..<4 { watcher.check() }
        XCTAssertEqual(seen.count, 2)
    }
}
#endif
