import UIKit
import XCTest

/// The bar at the bottom: paste, search and boards, in that order.
final class BottomBarTests: XCTestCase {
    private let app = XCUIApplication()

    @MainActor private func shot(_ name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["CLIPLET_SCREENSHOTS"] else { return }
        try XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(dir)/bar-\(name).png"))
    }

    @MainActor func testBottomBar() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("the search field is at the top before iOS 26") }
        continueAfterFailure = false
        let text = "Pasted \(UUID().uuidString)"
        UIPasteboard.general.string = text
        app.launch()
        let paste = app.buttons["Paste"].firstMatch
        let search = app.searchFields.firstMatch, boards = app.buttons["Boards"].firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        for element in [paste, search, boards] {
            XCTAssertGreaterThan(element.frame.minY, app.frame.height * 0.85)
        }
        XCTAssertLessThan(paste.frame.maxX, search.frame.minX)
        XCTAssertLessThan(search.frame.maxX, boards.frame.minX)
        try await Task.sleep(for: .seconds(1))
        try shot("ready")

        // Pastes without a permission prompt
        paste.tap()
        let entry = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ AND elementType != %d", text, XCUIElement.ElementType.application.rawValue
        )).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 8))
        try shot("pasted")

        search.tap()
        search.typeText("no such entry")
        XCTAssertTrue(entry.waitForNonExistence(timeout: 5))
        try shot("searching")
    }

    /// Copies something new and expects the button to save it.
    @MainActor private func assertPastes(at x: CGFloat = 0.5, _ when: String, line: UInt = #line) async throws {
        let text = "Pasted \(when) \(UUID().uuidString.prefix(8))"
        UIPasteboard.general.string = text
        try await Task.sleep(for: .seconds(1))
        try await assertSaves(text, at: x, when, line: line)
    }

    @MainActor private func assertSaves(_ text: String, at x: CGFloat = 0.5, _ when: String, line: UInt = #line) async throws {
        // The whole glass circle, as wide as the boards button's, not only the control in it.
        let paste = app.buttons["Paste"].firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 30), line: line)
        let center = CGPoint(x: paste.frame.midX, y: paste.frame.midY)
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: center.x + (x - 0.5) * 46, dy: center.y)).tap()
        let entry = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 6), "nothing was pasted \(when)", line: line)
    }

    @MainActor private func choose(_ theme: String) {
        app.buttons["Settings"].firstMatch.tap()
        XCTAssertTrue(app.buttons[theme].firstMatch.waitForExistence(timeout: 8))
        app.buttons[theme].firstMatch.tap()
        app.buttons["Done"].firstMatch.tap()
    }

    @MainActor func testPasteAfterThemeChange() async throws {
        app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 30))
        for theme in ["Dark", "Light"] {
            choose(theme)
            try await Task.sleep(for: .seconds(1.5))
            try await assertPastes("in \(theme)")
        }
        choose("System")
    }

    @MainActor func testPasteAtTheEdge() async throws {
        app.launch()
        try await assertPastes(at: 0.06, "at the left edge")
        try await assertPastes(at: 0.94, "at the right edge")
    }

    @MainActor func testPasteComingBack() async throws {
        app.launch()
        XCTAssertTrue(app.buttons["Paste"].waitForExistence(timeout: 30))
        XCUIDevice.shared.press(.home)
        try await Task.sleep(for: .seconds(2))
        let text = "Copied elsewhere \(UUID().uuidString.prefix(8))"
        UIPasteboard.general.string = text
        app.activate()
        try await Task.sleep(for: .seconds(1.5))
        try await assertSaves(text, "after coming back")
    }

    @MainActor func testPasteAfterSearching() async throws {
        app.launch()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 30))
        search.tap()
        app.buttons["close"].firstMatch.tap()
        try await assertPastes("after searching")
    }
}
