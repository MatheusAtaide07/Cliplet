import ClipletKit
import ClipletUI
import Combine
import SwiftUI

@main
struct ClipletApp: App {
    @State private var model = HistoryModel(clipboard: Pasteboard.put)
    @AppStorage(Theme.key, store: Theme.defaults) private var theme = Theme.system
    @Environment(\.scenePhase) private var scenePhase

    init() {
        ChangeSignal.startForwarding()
    }

    var body: some Scene {
        WindowGroup {
            HistoryView(model: model, theme: $theme)
                .preferredColorScheme(theme.colorScheme)
                .task { model.start() }
                // The action extension saved something while the app was running.
                .onReceive(NotificationCenter.default.publisher(for: ChangeSignal.didChange)) { _ in
                    model.reload()
                }
                .onChange(of: scenePhase) { _, phase in
                    model.scenePhaseChanged(phase)
                }
        }
    }
}
