import ClipletKit
import ClipletUI
import SwiftUI

/// The theme and how long the history is kept, both for this device only.
struct SettingsView: View {
    let model: HistoryModel
    @Binding var theme: Theme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Picker("Theme", selection: $theme) {
                    ForEach(Theme.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                }
                .pickerStyle(.inline)
                if model.store != nil { RetentionPicker(model: model) }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
