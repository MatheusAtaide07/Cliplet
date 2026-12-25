import ClipletKit
import SwiftUI

struct HistoryView: View {
    @Bindable var model: HistoryModel
    @Binding var theme: Theme
    @State private var sheet: Sheet?
    @State private var deleting: EntrySummary?

    private enum Sheet: Identifiable {
        case boards, cloud, entryBoards(EntrySummary)

        var id: String {
            switch self {
            case .boards: "boards"
            case .cloud: "cloud"
            case .entryBoards(let e): e.id
            }
        }
    }

    var body: some View {
        NavigationStack {
            content
                .navigationBarTitleDisplayMode(.inline) // no title: keeps its space from being reserved
                .toolbar { toolbar }
                .overlay(alignment: .bottom) { banner }
                .animation(.default, value: model.banner)
        }
        .onChange(of: model.filters) { model.reload() }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .boards: BoardsView(model: model)
            case .cloud: if let cloud = model.cloud { CloudView(model: model, cloud: cloud) }
            case .entryBoards(let entry): EntryBoardsView(model: model, entry: entry)
            }
        }
        .confirmationDialog("Delete this entry?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { entry in
            Button("Remove from this device") { model.delete(entry) }
            Button("Delete everywhere", role: .destructive) { model.delete(entry, everywhere: true) }
        } message: { _ in
            Text("It is in the cloud. Deleting it everywhere also removes it from your other devices.")
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Cloud", systemImage: cloudSymbol) { sheet = .cloud }
                .disabled(model.cloud == nil)
        }
        ToolbarItem(placement: .topBarLeading) {
            Button("Boards", systemImage: "square.grid.2x2") { sheet = .boards }
        }
        ToolbarItem(placement: .topBarLeading) {
            Menu("Theme", systemImage: theme.symbol) {
                Picker("Theme", selection: $theme) {
                    ForEach(Theme.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                }
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            // The system Paste button reads the clipboard without a permission prompt.
            PasteButton(supportedContentTypes: Capture.pasteTypes) { providers in
                Task { @MainActor in model.paste(providers) }
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.capsule)
        }
    }

    private var cloudSymbol: String {
        guard let cloud = model.cloud, cloud.status.isConnected else { return "icloud.slash" }
        if cloud.problem != nil { return "exclamationmark.icloud" }
        return cloud.isSyncing ? "arrow.triangle.2.circlepath.icloud" : "icloud"
    }

    @ViewBuilder
    private var content: some View {
        if let error = model.openError {
            ContentUnavailableView("Can't open the history", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
        } else {
            list
                .searchable(text: $model.filters.text, placement: .navigationBarDrawer(displayMode: .always),
                            prompt: "Text, links and file names")
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
        }
    }

    private var list: some View {
        List {
            FilterBar(model: model)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
            ForEach(model.entries) { entry in
                Button {
                    model.copy(entry)
                } label: {
                    EntryRow(entry: entry, imageURL: entry.kind == .image ? model.mediaURL(for: entry) : nil,
                             boards: model.boards.filter { entry.boardIds.contains($0.id) })
                }
                .buttonStyle(.plain)
                .swipeActions(edge: .trailing) { deleteButton(entry) }
                .swipeActions(edge: .leading) {
                    Button("Boards", systemImage: "square.grid.2x2") { sheet = .entryBoards(entry) }.tint(.blue)
                    cloudButton(entry)
                }
                .contextMenu {
                    Button("Copy", systemImage: "doc.on.doc") { model.copy(entry) }
                    Button("Boards…", systemImage: "square.grid.2x2") { sheet = .entryBoards(entry) }
                    cloudButton(entry)
                    deleteButton(entry)
                }
            }
            if model.entries.isEmpty {
                empty
                    .frame(maxWidth: .infinity)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .refreshable {
            model.reload()
            try? await model.cloud?.syncNow(retryFailed: true)
        }
    }

    @ViewBuilder
    private var empty: some View {
        if model.filters.isActive {
            ContentUnavailableView {
                Label("No matching entries", systemImage: "magnifyingglass")
            } description: {
                Text("Try other words or fewer filters.")
            } actions: {
                Button("Clear filters") { model.filters = Filters() }.buttonStyle(.bordered)
            }
        } else {
            ContentUnavailableView {
                Label("No entries yet", systemImage: "doc.on.clipboard")
            } description: {
                Text("In any app, tap Share and choose “Copy to clipboard history”. Or copy something and tap the Paste button.")
            }
        }
    }

    /// Entries that may have a copy elsewhere ask first. Their button has no destructive role:
    /// the list would already animate the row away behind the question.
    @ViewBuilder
    private func deleteButton(_ entry: EntrySummary) -> some View {
        switch entry.syncStatus {
        case .localOnly, .pendingUpload, .pendingRemoteDelete:
            Button("Delete", systemImage: "trash", role: .destructive) { model.delete(entry) }
        case .synced, .remoteOnly, .pendingDownload:
            Button("Delete", systemImage: "trash") { deleting = entry }.tint(.red)
        }
    }

    @ViewBuilder
    private func cloudButton(_ entry: EntrySummary) -> some View {
        if model.cloud?.status.isConnected == true {
            if entry.syncStatus == .localOnly {
                Button("Send to cloud", systemImage: "icloud.and.arrow.up") { model.send(entry) }.tint(.indigo)
            } else if entry.syncStatus == .remoteOnly {
                Button("Download", systemImage: "icloud.and.arrow.down") { Task { await model.download(entry) } }
                    .tint(.indigo)
            }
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
