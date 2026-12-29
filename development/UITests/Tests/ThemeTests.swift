import UIKit
import XCTest

/// The theme in the settings: dark and light apply at once, everywhere, and are remembered.
final class ThemeTests: XCTestCase {
    private let app = XCUIApplication()

    @MainActor private func shot(_ name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["CLIPLET_SCREENSHOTS"] else { return }
        try XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(dir)/theme-\(name).png"))
    }

    /// How bright the screen is on average, from 0 to 1.
    @MainActor private func brightness() throws -> Double {
        let image = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
        var pixel: UInt8 = 0
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Double(pixel) / 255
    }

    @MainActor private func assertDark(_ dark: Bool, line: UInt = #line) async throws {
        try await Task.sleep(for: .seconds(1.5)) // animations
        let value = try brightness()
        XCTAssertTrue(dark ? value < 0.35 : value > 0.65, "brightness \(value)", line: line)
    }

    @MainActor private func choose(_ theme: String) {
        app.buttons["Settings"].firstMatch.tap()
        let option = app.buttons[theme].firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 8))
        option.tap()
        app.buttons["Done"].firstMatch.tap()
    }

    /// run.sh runs this on a light and on a dark device. (`XCUIDevice.appearance` can't switch it
    /// here: on the iOS 27.3 simulator the app doesn't notice.)
    @MainActor func testThemes() async throws {
        continueAfterFailure = false
        let deviceIsDark = ProcessInfo.processInfo.environment["CLIPLET_DEVICE_DARK"] == "1"
        let device = deviceIsDark ? "on-dark" : "on-light"
        app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 30))
        choose("System")
        try await assertDark(deviceIsDark)

        choose("Dark")
        try await assertDark(true)
        try shot("\(device)-dark-list")
        for sheet in ["Boards", "Cloud sync"] {
            app.buttons[sheet].firstMatch.tap()
            try await assertDark(true)
            try shot("\(device)-dark-\(sheet.lowercased())")
            app.buttons["Done"].firstMatch.tap()
        }
        app.terminate()
        app.launch()
        try await assertDark(true)

        choose("Light")
        try await assertDark(false)
        try shot("\(device)-light-list")
        choose("System") // follows the device again
        try await assertDark(deviceIsDark)
    }
}
