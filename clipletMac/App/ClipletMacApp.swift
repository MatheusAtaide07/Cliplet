import ClipletKit
import SwiftUI

@main
struct ClipletMacApp: App {
    @State private var model = HistoryModel()
    @AppStorage(Theme.key, store: Theme.defaults) private var theme = Theme.system

    var body: some Scene {
        Window("Cliplet", id: "history") {
            HistoryView(model: model)
                .frame(minWidth: 380, minHeight: 320)
                .preferredColorScheme(theme.colorScheme)
                .task { model.start() }
        }
        .defaultSize(width: 520, height: 640)
    }
}
