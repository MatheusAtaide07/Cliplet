import AppKit
import ClipletKit
import ClipletUI
import SwiftUI

/// Capturing starts with the app and goes on while the panel is closed.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let capture: ClipboardCapture
    let model: HistoryModel
    private(set) var panel: HistoryPanel?
    private var purgeTimer: Timer?

    /// Only SwiftUI can open its windows, so the app hands this over.
    var openSettings: OpenSettingsAction?

    override init() {
        let capture = ClipboardCapture()
        self.capture = capture
        model = HistoryModel { try capture.put($0, store: $1) }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyTheme()
        model.start()
        capture.start(model)
        panel = HistoryPanel(model: model, capture: capture) { [weak self] in self?.showSettings($0) }
        // Opened at login, Cliplet only captures, without a panel in the way.
        if !LoginItem.startedTheApp { panel?.open() }
        // The app stays open for weeks, so expired entries are looked for every hour (like the
        // Linux daemon does).
        purgeTimer = Timer.scheduledTimer(withTimeInterval: 60 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = try? self?.model.store?.purgeExpired()
                self?.model.reload()
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        capture.checkAccess()
        model.reload()
        model.cloud?.syncSoon()
    }

    func applicationWillTerminate(_ notification: Notification) { model.finishDeleting() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// A click on the Dock icon, or opening the app again.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        panel?.open()
        return false
    }

    /// For the settings and the panel. (SwiftUI's `preferredColorScheme` doesn't go back to
    /// the system's on a Mac: what is in the window stays as it was.)
    func applyTheme() {
        NSApp.appearance = switch Theme.current {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    func showSettings(_ tab: SettingsTab) {
        UserDefaults.standard.set(tab.rawValue, forKey: SettingsTab.key)
        // The panel never made Cliplet the active app, so macOS may turn down a plain `activate()`
        // and leave the settings behind the other windows.
        NSApp.activate(ignoringOtherApps: true)
        openSettings?()
    }
}
