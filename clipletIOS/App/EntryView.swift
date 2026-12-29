import ClipletKit
import ClipletUI
import SwiftUI

/// One entry in full: all of its text, or the whole image, and everything that can be done with it.
struct EntryView: View {
    let model: HistoryModel
    /// As it was when this opened.
    let opened: EntrySummary
    let showBoards: () -> Void
    let connect: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var text: String?
    @State private var deleting: [EntrySummary] = []

    private var entry: EntrySummary { model.entries.first { $0.id == opened.id } ?? opened }
    private var fileURL: URL? { entry.filePath.flatMap { model.store?.mediaURL($0) } }
    private var link: URL? { entry.kind == .link ? text.flatMap { URL(string: $0) } : nil }

    var body: some View {
        NavigationStack {
            EntryContent(model: model, entry: entry, text: $text)
                .navigationTitle(entry.kind.label)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
                .banner(model)
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Color(.systemBackground)) // for reading, not glass with cards behind it
        .deleteConfirmation($deleting, model: model)
        .onChange(of: model.isDeleting(opened)) { _, isDeleting in if isDeleting { dismiss() } }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { dismiss() } }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if let link { Button("Open link", systemImage: "safari") { openURL(link) } }
            share
        }
        ToolbarItemGroup(placement: .bottomBar) {
            Button("Boards…", systemImage: "square.grid.2x2", action: showBoards)
            EntryCloudButton(entry: entry, model: model, connect: connect)
            EntryDeleteButton(entries: [entry], model: model, asking: $deleting)
            Spacer()
            Button("Copy") { model.copy(entry) { dismiss() } }.fontWeight(.semibold)
        }
    }

    @ViewBuilder
    private var share: some View {
        if let link {
            ShareLink(item: link)
        } else if let text {
            ShareLink(item: text)
        } else if let fileURL {
            ShareLink(item: fileURL, preview: SharePreview(entry.fileName ?? entry.kind.label))
        }
    }
}

/// What holding a card shows: the text, as much as fits.
struct EntryPreview: View {
    let model: HistoryModel
    let entry: EntrySummary

    var body: some View {
        // Read here, not later: the preview gets its size when it appears.
        if entry.kind == .text || entry.kind == .link,
           let text = (try? model.store?.fullText(id: entry.id, maxBytes: 4000)) ?? nil {
            Text(text)
                .font(.body)
                .lineLimit(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .frame(width: 340)
        } else {
            EntryCard(entry: entry, imageURL: model.imageURL(for: entry),
                      boards: model.boards.filter { entry.boardIds.contains($0.id) })
                .frame(width: 300)
        }
    }
}
