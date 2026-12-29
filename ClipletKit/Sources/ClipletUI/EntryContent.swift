import ClipletKit
import SwiftUI

/// What is in an entry, in full: all of its text, or the whole image. Colors, files and what is
/// only in the cloud show as a big card.
public struct EntryContent: View {
    let model: HistoryModel
    let entry: EntrySummary
    /// All the text, once it is read. For the buttons around this too.
    @Binding var text: String?

    public init(model: HistoryModel, entry: EntrySummary, text: Binding<String?>) {
        self.model = model
        self.entry = entry
        _text = text
    }

    public var body: some View {
        content
            // Again once it is downloaded.
            .task(id: entry.needsDownload) { await loadText() }
    }

    @ViewBuilder
    private var content: some View {
        if let text, entry.kind != .color {
            #if os(iOS)
            FullText(text: text).ignoresSafeArea(edges: .vertical)
            #else
            FullText(text: text)
            #endif
        } else if let url = model.imageURL(for: entry) {
            AsyncImage(url: url) { $0.resizable().scaledToFit() } placeholder: { ProgressView() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
                .accessibilityLabel("Image")
        } else {
            ScrollView {
                EntryCard(entry: entry, imageURL: nil, boards: model.boards.filter { entry.boardIds.contains($0.id) })
                    .frame(maxWidth: 360)
                    .padding()
                if entry.needsDownload {
                    Text("Only the beginning is on this device. Copy or download it to get the rest.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.horizontal)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    /// Big texts are files, so not on the main thread.
    private func loadText() async {
        guard let store = model.store else { return }
        let id = entry.id
        text = await Task.detached { try? store.fullText(id: id) }.value
    }
}

/// In the corner of a card: opens the entry in full. The rest of the card copies it. Hidden from
/// VoiceOver, which gets it as an action of the card.
public struct ShowEntryButton: View {
    public static let title = "Show entry"
    public static let symbol = "arrow.up.left.and.arrow.down.right"
    let action: () -> Void

    public init(action: @escaping () -> Void) { self.action = action }

    public var body: some View {
        Button(action: action) {
            Image(systemName: Self.symbol)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .background(.regularMaterial, in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // stays in its corner
        .help(Self.title)
        .accessibilityHidden(true)
    }
}

// Text to read and select, of any length: SwiftUI's `Text` lays all of it out at once.
#if os(iOS)
private struct FullText: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textColor = .label
        view.dataDetectorTypes = .link
        view.alwaysBounceVertical = true
        view.textContainerInset = UIEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text { view.text = text }
    }
}
#else
private struct FullText: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isRichText = false
            view.drawsBackground = false
            view.font = .systemFont(ofSize: 14)
            view.textColor = .labelColor
            view.textContainerInset = NSSize(width: 12, height: 14)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        view.string = text
    }
}
#endif
