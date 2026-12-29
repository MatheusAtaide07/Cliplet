import ClipletKit
import ClipletUI
import SwiftUI

/// One entry in full, in place of the others in the panel, with everything that can be done with it.
struct EntryView<Boards: View>: View {
    let model: HistoryModel
    let entry: EntrySummary
    @Binding var deleting: [EntrySummary]
    let copy: () -> Void
    let openLink: (URL) -> Void
    let connect: () -> Void
    let back: () -> Void
    @ViewBuilder let boards: Boards
    @State private var text: String?

    private var link: URL? { entry.kind == .link ? text.flatMap { URL(string: $0) } : nil }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Button("Back", systemImage: "chevron.left", action: back)
                Text(entry.kind.label).font(.headline).padding(.leading, 4)
                Spacer()
                if let link { Button("Open link", systemImage: "safari") { openLink(link) } }
                boards.fixedSize()
                EntryCloudButton(entry: entry, model: model, connect: connect)
                EntryDeleteButton(entries: [entry], model: model, asking: $deleting)
                Button("Copy", systemImage: "doc.on.doc", action: copy)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
            EntryContent(model: model, entry: entry, text: $text)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Not see-through: this is for reading.
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .frame(maxWidth: 860) // lines that aren't too long to read
        .padding(.horizontal, 16)
        .onChange(of: model.isDeleting(entry)) { _, isDeleting in if isDeleting { back() } }
    }
}
