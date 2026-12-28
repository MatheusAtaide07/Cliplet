import ClipletKit
import ClipletUI
import SwiftUI

/// The history window: the entries as squares, as many side by side as fit. A click copies one.
struct HistoryView: View {
    @Bindable var model: HistoryModel

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 160, maximum: 240), spacing: 12)], spacing: 12) {
                ForEach(model.entries) { entry in
                    Button {
                        model.copy(entry)
                    } label: {
                        EntryCard(entry: entry, imageURL: model.imageURL(for: entry))
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Copy", systemImage: "doc.on.doc") { model.copy(entry) }
                        Button("Delete", systemImage: "trash", role: .destructive) { model.delete(entry) }
                    }
                }
            }
            .padding()
        }
        .overlay { placeholder }
        .safeAreaInset(edge: .top, spacing: 0) { notice }
        .overlay(alignment: .bottom) { banner }
        .animation(.default, value: model.banner)
        .searchable(text: $model.searchText, prompt: "Search")
        .onChange(of: model.searchText) { model.reload() }
    }

    @ViewBuilder
    private var placeholder: some View {
        if let error = model.error {
            ContentUnavailableView("Can't open the history", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
        } else if model.entries.isEmpty {
            if model.searchText.isEmpty {
                ContentUnavailableView("No entries yet", systemImage: "doc.on.clipboard",
                                       description: Text("What you copy in any app shows up here."))
            } else {
                ContentUnavailableView.search(text: model.searchText)
            }
        }
    }

    /// Why copies may not be showing up, and how to fix it.
    @ViewBuilder
    private var notice: some View {
        if model.isPaused {
            notice("Capturing is paused.", button: "Resume") { model.isPaused = false }
        } else if model.access != .allowed {
            notice(model.access == .denied
                   ? "macOS isn't letting Cliplet see what you copy."
                   : "macOS may ask each time you copy. To stop that, allow Cliplet in System Settings.",
                   button: "Open Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Pasteboard")!)
            }
        }
    }

    private func notice(_ text: String, button: String, action: @escaping () -> Void) -> some View {
        HStack {
            Text(text).font(.callout)
            Spacer()
            Button(button, action: action)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    @ViewBuilder
    private var banner: some View {
        if let message = model.banner {
            Text(message)
                .font(.callout.weight(.medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 20)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
