import ClipletKit
import SwiftUI

/// After how long unused entries are deleted, a section for the settings. A choice that would
/// delete entries right away asks first.
public struct RetentionPicker: View {
    let model: HistoryModel
    @State private var asking: Choice?

    private struct Choice {
        let days: Int
        let expired: Int
        var entries: String { expired == 1 ? "1 entry" : "\(expired) entries" }
    }

    public init(model: HistoryModel) { self.model = model }

    public var body: some View {
        Section {
            Picker("Delete unused entries after", selection: Binding(get: { model.retentionDays }, set: choose)) {
                ForEach(options, id: \.self) { Text($0 == 0 ? "Never" : "\($0) days").tag($0) }
            }
            .confirmationDialog("Delete \(asking?.entries ?? "") now?", isPresented: Binding(
                get: { asking != nil }, set: { if !$0 { asking = nil } }
            ), titleVisibility: .visible, presenting: asking) { choice in
                Button("Delete \(choice.entries)", role: .destructive) { model.setRetention(days: choice.days) }
                Button("Cancel", role: .cancel) {}
            } message: { choice in
                Text("Not used for \(choice.days) days. This can't be undone.")
            }
        } footer: {
            Text("Entries you haven't copied for this long are deleted from this device. Entries in a board are kept, and what you sent to the cloud stays there.")
        }
    }

    /// The setting may have a value from outside the app.
    private var options: [Int] {
        let own = model.retentionDays
        return Retention.options.contains(own) ? Retention.options : [own] + Retention.options
    }

    private func choose(_ days: Int) {
        let expired = model.expiredCount(days: days)
        if expired > 0 { asking = Choice(days: days, expired: expired) } else { model.setRetention(days: days) }
    }
}
