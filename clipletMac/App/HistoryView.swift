import ClipletKit
import SwiftUI

/// The history window. A plain list for now: the entry squares, filters and actions come from
/// the iOS app next.
struct HistoryView: View {
    @Bindable var model: HistoryModel

    var body: some View {
        List(model.entries) { entry in
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.previewText ?? entry.fileName ?? "").lineLimit(2)
                Text("\(entry.kind.rawValue.capitalized) · \(entry.lastUsed.formatted(.relative(presentation: .named)))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        }
        .overlay {
            if let error = model.error {
                ContentUnavailableView("Can't open the history", systemImage: "exclamationmark.triangle",
                                       description: Text(error))
            } else if model.entries.isEmpty {
                if model.searchText.isEmpty {
                    ContentUnavailableView("No entries yet", systemImage: "doc.on.clipboard")
                } else {
                    ContentUnavailableView.search(text: model.searchText)
                }
            }
        }
        .searchable(text: $model.searchText, prompt: "Search")
        .onChange(of: model.searchText) { model.reload() }
    }
}
