import ClipletKit
import ClipletUI
import SwiftUI

/// The history is in a panel of its own (`HistoryPanel`). Only the settings are a normal window.
@main
struct ClipletMacApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @AppStorage(Theme.key, store: Theme.defaults) private var theme = Theme.system
    @Environment(\.openSettings) private var openSettings

    var body: some Scene {
        let _ = delegate.openSettings = openSettings

        Settings {
            SettingsView(model: delegate.model, capture: delegate.capture, theme: $theme)
        }
        .onChange(of: theme) { delegate.applyTheme() }
    }
}
