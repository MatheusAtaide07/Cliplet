import ClipletKit
import SwiftUI

@main
struct ClipletMacApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @AppStorage(Theme.key, store: Theme.defaults) private var theme = Theme.system

    var body: some Scene {
        Window("Cliplet", id: "history") {
            HistoryView(model: delegate.model)
                .frame(minWidth: 380, minHeight: 320)
                .preferredColorScheme(theme.colorScheme)
        }
        .defaultSize(width: 560, height: 640)

        MenuBarExtra {
            MenuBarMenu(model: delegate.model)
        } label: {
            Image(systemName: "paperclip")
                .opacity(delegate.model.isPaused ? 0.4 : 1)
                .accessibilityLabel(delegate.model.isPaused ? "Cliplet, paused" : "Cliplet")
        }
    }
}

/// Capturing starts with the app, not with the window, and goes on when the window is closed.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = HistoryModel()

    func applicationDidFinishLaunching(_ notification: Notification) { model.start() }
    func applicationDidBecomeActive(_ notification: Notification) { model.becameActive() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

private struct MenuBarMenu: View {
    @Bindable var model: HistoryModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Open Cliplet") {
            openWindow(id: "history")
            NSApp.activate()
        }
        Toggle("Pause capturing", isOn: $model.isPaused)
        Divider()
        Button("Quit Cliplet") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
