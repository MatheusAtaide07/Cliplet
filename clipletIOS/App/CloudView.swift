import ClipletUI
import SwiftUI

/// The cloud screen: connect a Supabase project, or the state of the connected one.
struct CloudView: View {
    let model: HistoryModel
    let cloud: CloudModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            CloudForm(model: model, cloud: cloud) { Pasteboard.put($0) }
                .navigationTitle("Cloud sync")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
