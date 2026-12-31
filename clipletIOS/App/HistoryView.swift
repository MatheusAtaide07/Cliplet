import ClipletKit
import ClipletUI
import SwiftUI

struct HistoryView: View {
    @Bindable var model: HistoryModel
    @Binding var theme: Theme
    @Environment(\.horizontalSizeClass) private var horizontalSize
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var sheet: Sheet?
    @State private var deleting: [EntrySummary] = []

    private enum Sheet: Identifiable {
        case boards, cloud, settings, entry(EntrySummary), entryBoards(EntrySummary)

        var id: String {
            switch self {
            case .boards: "boards"
            case .cloud: "cloud"
            case .settings: "settings"
            case .entry(let e): "entry " + e.id
            case .entryBoards(let e): e.id
            }
        }
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline) // keeps space from being reserved when there is no title
                .toolbar { toolbar }
                .banner(model)
        }
        .onChange(of: model.filters) { model.reload() }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .boards: BoardsView(model: model)
            case .cloud: if let cloud = model.cloud { CloudView(model: model, cloud: cloud) }
            case .settings: SettingsView(model: model, theme: $theme)
            case .entry(let entry):
                EntryView(model: model, opened: entry, showBoards: { self.sheet = .entryBoards(entry) },
                          connect: { self.sheet = .cloud })
            case .entryBoards(let entry): EntryBoardsView(model: model, entry: entry)
            }
        }
        .deleteConfirmation($deleting, model: model)
        .sensoryFeedback(.success, trigger: model.copies)
        .sensoryFeedback(.selection, trigger: model.selection?.count)
    }

    private var title: String {
        guard let selection = model.selection else { return "" }
        return selection.isEmpty ? "Select entries" : "\(selection.count) selected"
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if model.selection == nil {
            ToolbarItem(placement: .topBarLeading) {
                Button("Cloud sync", systemImage: model.cloudSymbol) { sheet = .cloud }
                    .disabled(model.cloud == nil)
            }
            ToolbarItem(placement: .topBarLeading) {
                Button("Settings", systemImage: "gearshape") { sheet = .settings }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Select") { model.startSelecting() }.disabled(model.entries.isEmpty)
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) { Button("Done") { model.stopSelecting() } }
        }
        // Along the bottom: paste, search, boards. While selecting: copy, search, delete. From iOS 26 the system draws them in Liquid Glass,
        // the spacers keep each in its own shape, and the search field moves up with the keyboard.
        ToolbarItem(placement: .bottomBar) {
            if let selection = model.selection {
                Button("Copy") { model.copy(selection) }
                    .fontWeight(.semibold)
                    .disabled(selection.isEmpty)
            } else {
                PasteControl(types: Capture.pasteTypes) { model.paste($0) }
                    .padding(-PasteControl.barPadding)
            }
        }
        if #available(iOS 26, *) {
            ToolbarSpacer(.flexible, placement: .bottomBar)
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
            ToolbarSpacer(.flexible, placement: .bottomBar)
        } else {
            ToolbarItem(placement: .bottomBar) { Spacer() } // the search field stays at the top
        }
        ToolbarItem(placement: .bottomBar) {
            if let selection = model.selection {
                EntryDeleteButton(entries: selection, model: model, asking: $deleting)
            } else {
                Button("Boards", systemImage: "square.grid.2x2") { sheet = .boards }
            }
        }
    }

    private var searchPlacement: SearchFieldPlacement {
        if #available(iOS 26, *) { .automatic } else { .navigationBarDrawer(displayMode: .always) }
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
    /// At the accessibility text sizes, one wide card, or two where there is room.
    private var columns: [GridItem] {
        if textSize.isAccessibilitySize {
            [GridItem(.adaptive(minimum: 280), spacing: 12, alignment: .top)]
        } else if horizontalSize == .compact, verticalSize == .regular {
            Array(repeating: GridItem(.flexible(), spacing: 12), count: 2)
        } else {
            [GridItem(.adaptive(minimum: 170), spacing: 12)]
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(model.entries) { entry in
                    if model.selection == nil {
                        card(entry)
                            .accessibilityAction(named: ShowEntryButton.title) { sheet = .entry(entry) }
                            .contextMenu {
                                Button("Copy", systemImage: "doc.on.doc") { model.copy(entry) }
                                Button(ShowEntryButton.title, systemImage: ShowEntryButton.symbol) { sheet = .entry(entry) }
                                Button("Select", systemImage: "checkmark.circle") { model.startSelecting(entry) }
                                Button("Boards…", systemImage: "square.grid.2x2") { sheet = .entryBoards(entry) }
                                EntryCloudButton(entry: entry, model: model) { sheet = .cloud }
                                EntryDeleteButton(entries: [entry], model: model, asking: $deleting)
                            } preview: {
                                EntryPreview(model: model, entry: entry)
                            }
                            .overlay(alignment: .topTrailing) { ShowEntryButton { sheet = .entry(entry) } }
                    } else {
                        card(entry)
                    }
                }
            }
            .padding(.horizontal)
            .padding(.bottom)
            if model.entries.isEmpty { empty }
        }
        // Always in view, so a filtered list doesn't look like the whole history.
        .pinnedOnTop { FilterBar(model: model) }
        .refreshable {
            model.reload()
            try? await model.cloud?.syncNow(retryFailed: true)
        }
    }

    /// A tap copies it, or selects it.
    private func card(_ entry: EntrySummary) -> some View {
        let isSelecting = model.selection != nil
        return Button {
            if isSelecting { model.toggleSelected(entry) } else { model.copy(entry) }
        } label: {
            EntryCard(entry: entry, imageURL: model.imageURL(for: entry),
                      boards: model.boards.filter { entry.boardIds.contains($0.id) },
                      isSelecting: isSelecting, position: model.selectedPosition(entry))
        }
        .buttonStyle(.plain)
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
                if model.retentionDays > 0 {
                    Text("\nEntries you don't use for \(model.retentionDays) days are deleted, unless they are in a board or in the cloud. You can change this in Settings.")
                }
            }
        }
    }
}

extension View {
    /// Keeps `bar` above what scrolls. From iOS 26 the system blurs what goes under it.
    @ViewBuilder
    fileprivate func pinnedOnTop(@ViewBuilder _ bar: () -> some View) -> some View {
        if #available(iOS 26, *) {
            safeAreaBar(edge: .top, spacing: 0, content: bar)
        } else {
            safeAreaInset(edge: .top, spacing: 0) { bar().background(.bar) }
        }
    }
}
