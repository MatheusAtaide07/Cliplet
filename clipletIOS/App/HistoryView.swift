import ClipletKit
import ClipletUI
import SwiftUI

struct HistoryView: View {
    @Bindable var model: HistoryModel
    @Binding var theme: Theme
    @Environment(\.horizontalSizeClass) private var horizontalSize
    @Environment(\.verticalSizeClass) private var verticalSize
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
            Menu("Theme", systemImage: theme.symbol) {
                Picker("Theme", selection: $theme) {
                    ForEach(Theme.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                }
            }
        }
        // Along the bottom: paste, search, boards. From iOS 26 the system draws them in Liquid Glass,
        // the spacers keep each in its own shape, and the search field moves up with the keyboard.
        ToolbarItem(placement: .bottomBar) {
            PasteControl(types: Capture.pasteTypes) { model.paste($0) }
                .padding(-PasteControl.barPadding)
        }
        if #available(iOS 26, *) {
            ToolbarSpacer(.flexible, placement: .bottomBar)
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
            ToolbarSpacer(.flexible, placement: .bottomBar)
        } else {
            ToolbarItem(placement: .bottomBar) { Spacer() } // the search field stays at the top
        }
        ToolbarItem(placement: .bottomBar) {
            Button("Boards", systemImage: "square.grid.2x2") { sheet = .boards }
        }
    }

    private var searchPlacement: SearchFieldPlacement {
        if #available(iOS 26, *) { .automatic } else { .navigationBarDrawer(displayMode: .always) }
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
            grid
                .searchable(text: $model.filters.text, placement: searchPlacement,
                            prompt: "Search")
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
        }
    }

    /// Two squares side by side. More where there is room: on iPad, or an iPhone on its side.
    private var columns: [GridItem] {
        if horizontalSize == .compact, verticalSize == .regular {
            Array(repeating: GridItem(.flexible(), spacing: 12), count: 2)
        } else {
            [GridItem(.adaptive(minimum: 170), spacing: 12)]
        }
    }

    private var grid: some View {
        ScrollView {
            FilterBar(model: model)
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(model.entries) { entry in
                    Button {
                        model.copy(entry)
                    } label: {
                        EntryCard(entry: entry, imageURL: entry.kind == .image ? model.mediaURL(for: entry) : nil,
                                  boards: model.boards.filter { entry.boardIds.contains($0.id) })
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Copy", systemImage: "doc.on.doc") { model.copy(entry) }
                        Button("Boards…", systemImage: "square.grid.2x2") { sheet = .entryBoards(entry) }
                        cloudButton(entry)
                        deleteButton(entry)
                    }
                }
            }
            .padding(.horizontal)
            .padding(.bottom)
            if model.entries.isEmpty { empty }
        }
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

    /// Entries that may have a copy elsewhere ask first.
    @ViewBuilder
    private func deleteButton(_ entry: EntrySummary) -> some View {
        switch entry.syncStatus {
        case .localOnly, .pendingUpload, .pendingRemoteDelete:
            Button("Delete", systemImage: "trash", role: .destructive) { model.delete(entry) }
        case .synced, .remoteOnly, .pendingDownload:
            Button("Delete", systemImage: "trash", role: .destructive) { deleting = entry }
        }
    }

    /// Sending needs a connected project: without one, the option leads to connecting it.
    @ViewBuilder
    private func cloudButton(_ entry: EntrySummary) -> some View {
        let isConnected = model.cloud?.status.isConnected == true
        switch entry.syncStatus {
        case .localOnly:
            Button("Send to database", systemImage: "icloud.and.arrow.up") {
                if isConnected { model.send(entry) } else { sheet = .cloud }
            }
            .disabled(model.cloud == nil)
        case .pendingUpload:
            Button("Waiting to be sent", systemImage: "arrow.up.circle") {}.disabled(true)
        case .synced:
            Button("In the database", systemImage: "checkmark.icloud") {}.disabled(true)
        case .remoteOnly where isConnected:
            Button("Download", systemImage: "icloud.and.arrow.down") { Task { await model.download(entry) } }
        case .remoteOnly, .pendingDownload, .pendingRemoteDelete:
            EmptyView()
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
