import ClipletKit
import Combine
import SwiftUI

@main
struct ClipletApp: App {
    @State private var model = HistoryModel()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        ChangeSignal.startForwarding()
    }

    var body: some Scene {
        WindowGroup {
            HistoryView(model: model)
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
