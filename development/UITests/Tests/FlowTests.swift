import CoreImage
import UIKit
import XCTest
@testable import ClipletCloud
@testable import ClipletKit

/// The second device's credentials: the Keychain is the app's.
private final class MemoryCredentials: CredentialStore, @unchecked Sendable {
    private var value: SpaceCredentials?
    func load() -> SpaceCredentials? { value }
    func save(_ c: SpaceCredentials) { value = c }
    func delete() { value = nil }
}

/// Goes through the app like a person would, with a second device made of ClipletKit.
/// Skipped unless started by development/UITests/run.sh.
final class FlowTests: XCTestCase {
    private let app = XCUIApplication()
    private var shots = 0

    /// Keeps a picture of the screen, numbered in order.
    @MainActor private func shot(_ name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["CLIPLET_SCREENSHOTS"] else { return }
        shots += 1
        try XCUIScreen.main.screenshot().pngRepresentation
            .write(to: URL(fileURLWithPath: "\(dir)/\(String(format: "%02d", shots))-\(name).png"))
    }

    /// Any element whose label contains the text: some rows are read as one element.
    @MainActor private func has(_ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ AND elementType != %d", text, XCUIElement.ElementType.application.rawValue
        )).firstMatch
    }

    @MainActor private func tap(_ element: XCUIElement, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 8), "missing \(element)", line: line)
        element.tap()
    }

    @MainActor private func assertShows(_ text: String, timeout: TimeInterval = 10, line: UInt = #line) {
        XCTAssertTrue(has(text).waitForExistence(timeout: timeout), "“\(text)” isn't on screen", line: line)
    }

    @MainActor private func assertHides(_ text: String, line: UInt = #line) {
        XCTAssertTrue(has(text).waitForNonExistence(timeout: 5), "“\(text)” is still on screen", line: line)
    }

    /// Syncs the second device until it sees what the app did, for up to 10 seconds.
    private func sync(_ peer: CloudSpace, until done: () throws -> Bool) async throws {
        for _ in 0..<20 {
            try await peer.sync()
            if try done() { return }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    @MainActor func testFlow() async throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        guard let url = env["CLIPLET_TEST_URL"], let key = env["CLIPLET_TEST_KEY"] else {
            throw XCTSkip("run through development/UITests/run.sh")
        }
        app.launch()
        assertShows("No entries yet", timeout: 30)
        try shot("empty")

        // A board
        tap(app.buttons["Boards"])
        tap(app.buttons["New board"].firstMatch)
        app.textFields["Name"].typeText("Work")
        tap(app.buttons["Color 3"])
        XCTAssertTrue(app.buttons["Color 3"].isSelected)
        try shot("board-editor")
        tap(app.buttons["Save"])
        assertShows("Work")
        try shot("boards")
        tap(app.buttons["Done"])

        // The space, with a wrong address first
        tap(app.buttons["Cloud"])
        try shot("join")
        tap(has("Set up a new space"))
        let urlField = app.textFields["Project URL"]
        let wrong = "http://example.com"
        tap(urlField)
        urlField.typeText(wrong)
        let keyField = app.descendants(matching: .any)
            .matching(NSPredicate(format: "placeholderValue == 'Publishable key'")).firstMatch
        tap(keyField)
        keyField.typeText(key)
        tap(app.buttons["Set up"])
        assertShows("The project URL must start with https://.")
        try shot("bad-url")
        urlField.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap() // the end of the text
        urlField.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: wrong.count) + url)
        tap(app.buttons["Set up"])
        XCTAssertTrue(app.buttons["I saved it"].waitForExistence(timeout: 15))
        try shot("recovery")
        tap(app.buttons["I saved it"])
        assertShows("This device")
        try shot("space")

        // A second device joins with the QR code on the screen
        tap(app.buttons["Add a device"])
        XCTAssertTrue(app.images["Pairing code"].waitForExistence(timeout: 8))
        try await Task.sleep(for: .seconds(1)) // the screen slides in
        try shot("qr")
        let screen = CIImage(cgImage: try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage))
        let codes = CIDetector(ofType: CIDetectorTypeQRCode, context: nil)?.features(in: screen)
        let pairing = try XCTUnwrap((codes?.first as? CIQRCodeFeature)?.messageString)
        let mac = DeviceInfo(name: "MacBook", platform: "macos")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = try Store(writer: ClipletDatabase.openInMemory(), dataDir: dir, device: mac)
        let peer = CloudSpace(store: store, credentials: MemoryCredentials(), device: mac)
        try await peer.join(PairingPayload(parsing: pairing))
        assertShows("MacBook joined")
        try shot("joined")

        // What it sends shows up by itself
        func send(_ item: Item?) throws -> String {
            guard case .new(let id, _, _, _) = try store.ingest(XCTUnwrap(item), source: .clipboard) else {
                throw XCTestError(.failureWhileWaiting)
            }
            try store.queueUpload(id: id)
            return id
        }
        let meeting = "Reunião amanhã às dez com a equipe", docs = "https://supabase.com/docs"
        let note = try send(store.textItem(meeting))
        let link = try send(store.textItem(docs))
        _ = try send(store.textItem("#ff5733"))
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 300)).pngData { context in
            for i in 0..<30 {
                UIColor(hue: CGFloat(i) / 30, saturation: 0.8, brightness: 0.9, alpha: 1).setFill()
                context.fill(CGRect(x: i * 10, y: 0, width: 10, height: 300))
            }
        }
        _ = try send(Item(kind: .image, mimeType: "image/png", fileName: "rainbow.png", previewText: "rainbow.png",
                          content: .file(store.stage(data: picture, ext: "png"))))
        let design = try store.createBoard(name: "Design", color: "#EC4899")
        try store.setBoard(design, member: true, entryId: link)
        try await peer.sync()
        app.navigationBars.buttons.firstMatch.tap() // back
        tap(app.buttons["Done"])
        assertShows("rainbow.png")
        try shot("list")

        // Filters and search
        tap(app.buttons["Type"])
        tap(app.buttons["Link"])
        assertHides("rainbow.png")
        try shot("type-link")
        tap(app.buttons["Board"])
        tap(app.buttons["Work"])
        assertShows("No matching entries")
        try shot("no-match")
        tap(app.buttons["Clear filters"].firstMatch)
        let search = app.searchFields.firstMatch
        tap(search)
        search.typeText("reuniao") // accents don't matter
        assertHides(docs)
        try shot("search")

        // A tap downloads and copies
        tap(has(meeting))
        assertShows("Copied")
        try shot("copied")

        // Into a board, which the other device sees
        has(meeting).swipeRight(velocity: .slow)
        try shot("swipe-right")
        tap(app.buttons["Boards"].firstMatch) // the toolbar's is hidden while searching
        assertShows("Add to boards")
        tap(has("Work"))
        try shot("entry-boards")
        tap(app.buttons["Done"])
        try await sync(peer) { try store.entry(id: note)?.boardIds.count == 1 }
        XCTAssertEqual(try store.entry(id: note)?.boardIds.count, 1)
        XCTAssertEqual(try store.boards().map(\.name).sorted(), ["Design", "Work"])

        // Delete everywhere: gone from the other device, and only that entry
        has(meeting).swipeLeft(velocity: .slow)
        tap(app.buttons["Delete"].firstMatch)
        XCTAssertTrue(app.buttons["Delete everywhere"].waitForExistence(timeout: 5))
        try shot("delete")
        app.buttons["Delete everywhere"].tap()
        try await sync(peer) { try store.entry(id: note) == nil }
        XCTAssertNil(try store.entry(id: note))
        XCTAssertNotNil(try store.entry(id: link))

        // To the background and back
        XCUIDevice.shared.press(.home)
        try await Task.sleep(for: .seconds(2))
        app.activate()
        _ = try send(store.textItem("while you were away"))
        try await peer.sync()
        tap(app.buttons["Clear filters"].firstMatch)
        assertShows("while you were away")
        try shot("after-background")

        // Still connected after a relaunch, until it disconnects
        app.terminate()
        app.launch()
        tap(app.buttons["Cloud"])
        assertShows("This device")
        try shot("space-again")
        app.swipeUp()
        tap(app.buttons["Disconnect this device"])
        try shot("disconnect")
        tap(app.buttons["Disconnect"].firstMatch)
        assertShows("Scan a pairing code")
        try shot("disconnected")
    }
}
