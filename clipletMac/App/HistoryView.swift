import ClipletKit
import ClipletUI
import SwiftUI

/// The panel at the bottom of the screen: search, the boards and the settings along the top, and
/// the entries as a row of squares. A click copies one, or selects it while selecting.
struct HistoryView: View {
    @Bindable var model: HistoryModel
    @Bindable var capture: ClipboardCapture
    @Bindable var state: PanelState
    let pick: ([EntrySummary]) -> Void
    let openSettings: (SettingsTab) -> Void
    @State private var deleting: [EntrySummary] = []
    @State private var deletingBoard: Board?
    @FocusState private var searchFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    /// Room for the panel with an entry in full and a notice in it, and its shadow.
    static let windowHeight: CGFloat = 440 + entryHeight - cardSize
    static let closingTime = 0.18
    private static let cardSize: CGFloat = 236
    private static let entryHeight: CGFloat = 460
    private static let shape = RoundedRectangle(cornerRadius: 30, style: .continuous)

    var body: some View {
        VStack(spacing: 0) {
            header
            notice
            content.frame(height: isShowingEntry ? Self.entryHeight : Self.cardSize)
        }
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity)
        .banner(model)
        .clipShape(Self.shape)
        .panelGlass(in: Self.shape)
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(reduceMotion ? nil : .snappy, value: isShowingEntry)
        .offset(y: state.isShown || reduceMotion ? 0 : isShowingEntry ? Self.windowHeight : 440)
        .opacity(state.isShown || !reduceMotion ? 1 : 0)
        .animation(state.isShown ? .spring(duration: 0.35, bounce: 0.15) : .easeIn(duration: Self.closingTime), value: state.isShown)
        .onChange(of: model.filters) {
            state.showing = nil // what was searched for is among the others
            model.reload()
        }
        .onChange(of: state.isSearching) { _, isSearching in
            // Closing the search ends it: nothing may stay filtered out of view.
            if !isSearching { model.filters = Filters(boardId: model.filters.boardId) }
        }
        .deleteConfirmation($deleting, model: model)
        .confirmationDialog("Delete “\(deletingBoard?.name ?? "")”?", isPresented: Binding(
            get: { deletingBoard != nil }, set: { if !$0 { deletingBoard = nil } }
        ), presenting: deletingBoard) { board in
            Button("Delete board", role: .destructive) { model.deleteBoard(board) }
        } message: { _ in
            Text("Its entries stay in the history.")
        }
    }

    // MARK: - Along the top

    private var header: some View {
        CenteredBar(spacing: 16) {
            search
            HStack(spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    boards
                    ScrollView(.horizontal) { boards }.scrollIndicators(.hidden)
                }
                Button("New board", systemImage: "plus") { state.editing = BoardDraft() }
                    .buttonStyle(BarButtonStyle())
                    .help("New board")
            }
            trailing
        }
        .padding(.horizontal, 14)
        .frame(height: 56)
        .animation(.snappy, value: model.selection == nil)
        .animation(.snappy, value: state.isSearching)
    }

    /// Selecting and the settings, or what to do with the selected entries.
    @ViewBuilder
    private var trailing: some View {
        if let selection = model.selection, state.editing == nil {
            HStack(spacing: 8) {
                Text(selection.isEmpty ? "Select entries" : "\(selection.count) selected")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                EntryDeleteButton(entries: selection, model: model, asking: $deleting)
                Button("Copy", systemImage: "doc.on.doc") {
                    // Read now: with Return, this may be the action from when fewer were selected.
                    if let now = model.selection { pick(now) }
                }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(state.isSearching ? nil : .defaultAction) // Return there is for the search
                    .disabled(selection.isEmpty)
                Button("Done") { model.stopSelecting() }
            }
            .fixedSize()
        } else {
            HStack(spacing: 4) {
                Button("Select", systemImage: "checkmark.circle") {
                    state.showing = nil
                    model.startSelecting()
                }
                .help("Select several entries (or ⌘-click them)")
                .disabled(model.entries.isEmpty)
                Button("Settings", systemImage: "gearshape") { openSettings(.general) }
                    .help("Settings")
            }
            .buttonStyle(BarButtonStyle())
        }
    }

    private var search: some View {
        HStack(spacing: 6) {
            Button(state.isSearching ? "Close search" : "Search", systemImage: "magnifyingglass") { state.isSearching.toggle() }
                .buttonStyle(BarButtonStyle(isOn: state.isSearching))
                .help(state.isSearching ? "Close search" : "Search")
            if state.isSearching {
                HStack(spacing: 0) {
                    TextField("Search", text: $model.filters.text)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        .onAppear { searchFocused = true }
                        .padding(.horizontal, 12)
                        .frame(width: 200, height: 30)
                        .background(.primary.opacity(0.08), in: Capsule())
                    FilterBar(model: model, showsBoards: false).fixedSize()
                }
                .transition(.opacity)
            }
        }
    }

    private var boards: some View {
        HStack(spacing: 4) {
            Button("All") { model.filters.boardId = nil }
                .buttonStyle(BarButtonStyle(isOn: model.filters.boardId == nil))
                .accessibilityAddTraits(model.filters.boardId == nil ? .isSelected : [])
            ForEach(model.boards) { board in
                let isOn = model.filters.boardId == board.id
                Button { model.filters.boardId = board.id } label: {
                    HStack(spacing: 6) {
                        BoardDot(color: board.color).scaleEffect(0.7)
                        Text(board.name).lineLimit(1)
                    }
                }
                .buttonStyle(BarButtonStyle(isOn: isOn))
                .accessibilityAddTraits(isOn ? .isSelected : [])
                .help("\(board.name): \(board.entryCount)")
                .contextMenu { boardActions(board) }
                if isOn {
                    // The same as a right-click, where it can be seen.
                    Menu("Edit or delete “\(board.name)”", systemImage: "ellipsis") { boardActions(board) }
                        .menuStyle(.button)
                        .menuIndicator(.hidden)
                        .buttonStyle(BarButtonStyle())
                        .help("Edit or delete “\(board.name)”")
                }
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private func boardActions(_ board: Board) -> some View {
        Button("Edit…", systemImage: "pencil") { state.editing = BoardDraft(board: board) }
        Button("Delete…", systemImage: "trash", role: .destructive) { deletingBoard = board }
    }

    // MARK: - Entries

    private var isShowingEntry: Bool { state.showing != nil && state.editing == nil }

    @ViewBuilder
    private var content: some View {
        if let draft = state.editing {
            BoardEditor(model: model, draft: draft) { state.editing = nil }.id(draft.id)
        } else if let opened = state.showing {
            let entry = model.entries.first { $0.id == opened.id } ?? opened
            EntryView(model: model, entry: entry, deleting: $deleting, copy: { pick([entry]) },
                      openLink: { openURL($0) }, connect: { openSettings(.cloud) }, back: { state.showing = nil }) {
                boardsMenu(entry)
            }
            .id(opened.id)
        } else {
            entries.overlay { placeholder }
        }
    }

    private var entries: some View {
        ScrollViewReader { scroll in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 12) {
                    ForEach(model.entries) { card($0).frame(width: Self.cardSize, height: Self.cardSize) }
                }
                .padding(.horizontal, 16)
            }
            .scrollIndicators(.never)
            .onChange(of: model.filters) {
                if let first = model.entries.first { scroll.scrollTo(first.id, anchor: .trailing) }
            }
        }
    }

    @ViewBuilder
    private func card(_ entry: EntrySummary) -> some View {
        if model.selection == nil {
            cardButton(entry)
                .accessibilityAction(named: ShowEntryButton.title) { state.showing = entry }
                .contextMenu {
                    Button("Copy", systemImage: "doc.on.doc") { pick([entry]) }
                    Button(ShowEntryButton.title, systemImage: ShowEntryButton.symbol) { state.showing = entry }
                    Button("Select", systemImage: "checkmark.circle") { model.startSelecting(entry) }
                    boardsMenu(entry)
                    EntryCloudButton(entry: entry, model: model) { openSettings(.cloud) }
                    Divider()
                    EntryDeleteButton(entries: [entry], model: model, asking: $deleting)
                }
                .overlay(alignment: .topTrailing) { ShowEntryButton { state.showing = entry } }
        } else {
            cardButton(entry)
        }
    }

    /// A click copies it. A ⌘-click, or any while selecting, selects it.
    private func cardButton(_ entry: EntrySummary) -> some View {
        Button {
            if model.selection != nil || NSEvent.modifierFlags.contains(.command) {
                model.toggleSelected(entry)
            } else {
                pick([entry])
            }
        } label: {
            EntryCard(entry: entry, imageURL: model.imageURL(for: entry),
                      boards: model.boards.filter { entry.boardIds.contains($0.id) },
                      isSelecting: model.selection != nil, position: model.selectedPosition(entry))
        }
        .buttonStyle(.plain)
    }

    private func boardsMenu(_ entry: EntrySummary) -> some View {
        Menu("Boards", systemImage: "square.grid.2x2") {
            ForEach(model.boards) { board in
                Toggle(board.name, isOn: Binding(
                    get: { entry.boardIds.contains(board.id) },
                    set: { model.setBoard(board, member: $0, entryId: entry.id) }))
            }
            if !model.boards.isEmpty { Divider() }
            Button("New board…") { state.editing = BoardDraft(entryId: entry.id) }
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        if let error = model.openError {
            ContentUnavailableView("Can't open the history", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
        } else if model.entries.isEmpty {
            if model.filters == Filters(boardId: model.filters.boardId), model.filters.boardId != nil {
                ContentUnavailableView("Nothing in this board yet", systemImage: "square.grid.2x2",
                                       description: Text("Right-click an entry and choose Boards to put it here."))
            } else if model.filters.isActive {
                ContentUnavailableView {
                    Label("No matching entries", systemImage: "magnifyingglass")
                } description: {
                    Text("Try other words or fewer filters.")
                } actions: {
                    Button("Clear filters") { model.filters = Filters() }
                }
            } else {
                ContentUnavailableView("No entries yet", systemImage: "doc.on.clipboard",
                                       description: Text("What you copy in any app shows up here."))
            }
        }
    }

    // MARK: - Notice

    /// Why copies may not be showing up, and how to fix it.
    @ViewBuilder
    private var notice: some View {
        if capture.isPaused {
            notice("Capturing is paused.", button: "Resume") { capture.isPaused = false }
        } else if capture.access != .allowed {
            notice(capture.access == .denied
                   ? "macOS isn't letting Cliplet see what you copy."
                   : "macOS may ask each time you copy. To stop that, allow Cliplet in System Settings.",
                   button: "Open Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Pasteboard")!)
            }
        }
    }

    private func notice(_ text: String, button: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Text(text).font(.callout)
            Button(button, action: action).controlSize(.small)
        }
        .padding(.bottom, 12)
    }
}

/// Three views in a row, the middle one in the center of the whole width. It makes way when the
/// sides need the room, and gets narrower only when there is none left.
private struct CenteredBar: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        return CGSize(width: proposal.width ?? sizes.map(\.width).reduce(spacing * 2, +),
                      height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let left = subviews[0].sizeThatFits(.unspecified).width, right = subviews[2].sizeThatFits(.unspecified).width
        let from = bounds.minX + left + spacing, to = bounds.maxX - right - spacing
        let middle = subviews[1].sizeThatFits(ProposedViewSize(width: max(0, to - from), height: bounds.height))
        let x = max(from, min(bounds.midX - middle.width / 2, to - middle.width))
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .unspecified)
        subviews[1].place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(middle))
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
    }
}

/// A button along the top: only its label, until the pointer is over it or it is on. A `Label`
/// shows as just its icon, in a circle.
private struct BarButtonStyle: ButtonStyle {
    var isOn = false

    func makeBody(configuration: Configuration) -> some View { Bar(configuration: configuration, isOn: isOn) }

    private struct Bar: View {
        let configuration: Configuration
        let isOn: Bool
        @State private var isOver = false

        var body: some View {
            configuration.label
                .labelStyle(BarLabelStyle())
                .fontWeight(isOn ? .semibold : .medium)
                .padding(.horizontal, 12)
                .frame(minWidth: 32, minHeight: 32)
                .background(.primary.opacity(configuration.isPressed ? 0.2 : isOn ? 0.14 : isOver ? 0.08 : 0), in: Capsule())
                .contentShape(Capsule())
                .onHover { isOver = $0 }
        }
    }
}

private struct BarLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.icon
            .font(.system(size: 15, weight: .medium))
            .frame(width: 32, height: 32)
            .padding(.horizontal, -12) // a circle, without the room text needs at its sides
    }
}

private extension View {
    /// Liquid Glass, or the blurred material before macOS 26.
    @ViewBuilder
    func panelGlass(in shape: RoundedRectangle) -> some View {
        if #available(macOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
                .overlay { shape.strokeBorder(.separator, lineWidth: 0.5) }
                .compositingGroup()
                .shadow(color: .black.opacity(0.25), radius: 8, y: 2)
        }
    }
}
