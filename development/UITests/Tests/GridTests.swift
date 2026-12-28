import UIKit
import XCTest

/// The entries: squares, two side by side, with a menu when held.
final class GridTests: XCTestCase {
    private let app = XCUIApplication()

    @MainActor private func shot(_ name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["CLIPLET_SCREENSHOTS"] else { return }
        try XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(dir)/grid-\(name).png"))
    }

    @MainActor private func card(_ text: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    @MainActor private func paste(line: UInt = #line, _ copy: () -> Void) async throws {
        copy()
        try await Task.sleep(for: .seconds(1)) // the button notices the new clipboard
        app.buttons["Paste"].firstMatch.tap()
        try await Task.sleep(for: .seconds(1.5))
    }

    @MainActor func testGrid() async throws {
        continueAfterFailure = false
        let id = String(UUID().uuidString.prefix(8))
        app.launch()
        XCTAssertTrue(app.buttons["Paste"].waitForExistence(timeout: 30))

        let picture = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 400)).image { context in
            for i in 0..<30 {
                UIColor(hue: CGFloat(i) / 30, saturation: 0.8, brightness: 0.9, alpha: 1).setFill()
                context.fill(CGRect(x: i * 30, y: 0, width: 30, height: 400))
            }
        }
        let board = UIPasteboard.general
        try await paste { board.image = picture }
        try await paste { board.string = "#ff5733" }
        try await paste { board.string = "https://example.com/\(id)/a/rather/long/address?with=parameters" }
        try await paste { board.string = "Note \(id). " + String(repeating: "A long text has to stay inside its square. ", count: 8) }

        let text = card("Note \(id)"), link = card("example.com/\(id)")
        XCTAssertTrue(text.waitForExistence(timeout: 8))
        XCTAssertTrue(link.waitForExistence(timeout: 8))
        XCTAssertTrue(card("#ff5733").exists || card("#FF5733").exists)
        XCTAssertTrue(card("Image, ").exists)
        try await Task.sleep(for: .seconds(2.5)) // the banner goes away
        try shot("cards")

        for frame in [text.frame, link.frame] { XCTAssertEqual(frame.width, frame.height, accuracy: 1) }
        XCTAssertEqual(text.frame.minY, link.frame.minY, accuracy: 1)
        XCTAssertEqual(link.frame.minX - text.frame.maxX, 12, accuracy: 1)
        XCTAssertEqual(text.frame.minX, app.frame.width - link.frame.maxX, accuracy: 1) // two fill the width

        text.press(forDuration: 1)
        XCTAssertTrue(app.buttons["Boards…"].waitForExistence(timeout: 5))
        try shot("menu")
        // Without a project, sending leads to connecting one
        app.buttons["Send to database"].firstMatch.tap()
        XCTAssertTrue(app.textFields["Project URL"].waitForExistence(timeout: 8))
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(app.textFields["Project URL"].waitForNonExistence(timeout: 5))

        text.press(forDuration: 1)
        XCTAssertTrue(app.buttons["Delete"].waitForExistence(timeout: 5))
        app.buttons["Delete"].firstMatch.tap()
        XCTAssertTrue(text.waitForNonExistence(timeout: 5))
        XCTAssertTrue(link.exists)
    }
}
