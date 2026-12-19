import ClipletKit
import SwiftUI

struct HistoryView: View {
    let model: HistoryModel

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Cliplet")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        // The system Paste button reads the clipboard without a permission prompt.
                        PasteButton(supportedContentTypes: Capture.pasteTypes) { providers in
                            Task { @MainActor in model.paste(providers) }
                        }
                        .labelStyle(.iconOnly)
                        .buttonBorderShape(.capsule)
                    }
                }
                .overlay(alignment: .bottom) { banner }
                .animation(.default, value: model.banner)
        }
    }

    @ViewBuilder
    private var content: some View {
        if let error = model.openError {
            ContentUnavailableView("Can't open the history", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
        } else if model.entries.isEmpty {
            ContentUnavailableView {
                Label("No entries yet", systemImage: "doc.on.clipboard")
            } description: {
                Text("In any app, tap Share and choose “Copy to clipboard history”. Or copy something and tap the Paste button.")
            }
        } else {
            List {
                ForEach(model.entries) { entry in
                    Button {
                        model.copy(entry)
                    } label: {
                        EntryRow(entry: entry, imageURL: entry.kind == .image ? model.mediaURL(for: entry) : nil)
                    }
                    .buttonStyle(.plain)
                    .swipeActions {
                        Button(role: .destructive) {
                            model.delete(entry)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            .listStyle(.plain)
            .refreshable { model.reload() }
        }
    }

    @ViewBuilder
    private var banner: some View {
        if let message = model.banner {
            Text(message)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 24)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
