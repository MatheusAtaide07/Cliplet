import ClipletKit
import ClipletUI
import SwiftUI

/// All boards: create, edit, delete, and tap one to see its entries.
struct BoardsView: View {
    let model: HistoryModel
    @Environment(\.dismiss) private var dismiss
    @State private var editing: BoardDraft?
    @State private var deleting: Board?

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.boards) { board in
                    Button {
                        model.filters = Filters(boardId: board.id)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            BoardDot(color: board.color)
                            Text(board.name)
                            Spacer()
                            Text(board.entryCount, format: .number).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows the entries in this board")
                    .swipeActions {
                        Button("Delete", systemImage: "trash") { deleting = board }.tint(.red)
                        Button("Edit", systemImage: "pencil") { editing = BoardDraft(board: board) }
                    }
                    .contextMenu {
                        Button("Edit", systemImage: "pencil") { editing = BoardDraft(board: board) }
                        Button("Delete", systemImage: "trash", role: .destructive) { deleting = board }
                    }
                }
            }
            .overlay {
                if model.boards.isEmpty {
                    ContentUnavailableView {
                        Label("No boards yet", systemImage: "square.grid.2x2")
                    } description: {
                        Text("Group entries by project, client or anything else. Entries in a board are never deleted automatically.")
                    } actions: {
                        Button("New board") { editing = BoardDraft() }.buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle("Boards")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("New board", systemImage: "plus") { editing = BoardDraft() }
                }
            }
            .sheet(item: $editing) { BoardEditor(model: model, draft: $0) }
            .confirmationDialog("Delete “\(deleting?.name ?? "")”?", isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }
            ), titleVisibility: .visible, presenting: deleting) { board in
                Button("Delete board", role: .destructive) { model.deleteBoard(board) }
            } message: { _ in
                Text("Its entries stay in the history.")
            }
        }
    }
}

struct BoardDot: View {
    let color: String
    var body: some View {
        Circle().fill(Color(hex: color) ?? .gray).frame(width: 14, height: 14).accessibilityHidden(true)
    }
}

/// What the editor starts from: an existing board, or a new one (optionally for an entry).
struct BoardDraft: Identifiable {
    let id = UUID()
    var board: Board?
    var entryId: String?
}

struct BoardEditor: View {
    let model: HistoryModel
    let draft: BoardDraft
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var color: String
    @State private var error: String?
    @FocusState private var nameFocused: Bool

    init(model: HistoryModel, draft: BoardDraft) {
        self.model = model
        self.draft = draft
        _name = State(initialValue: draft.board?.name ?? "")
        // A new board gets the first color not used yet.
        let used = Set(model.boards.map(\.color))
        _color = State(initialValue: draft.board?.color
            ?? Boards.colors.first { !used.contains($0) } ?? Boards.colors[0])
    }

    /// A board from another device may have a color outside the palette.
    private var colors: [String] {
        guard let own = draft.board?.color, !Boards.colors.contains(own) else { return Boards.colors }
        return [own] + Boards.colors
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .focused($nameFocused)
                        .submitLabel(.done)
                        .onSubmit(save)
                } footer: {
                    if let error { Text(error).foregroundStyle(.red) }
                }
                Section("Color") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 44))], spacing: 12) {
                        ForEach(Array(colors.enumerated()), id: \.element) { index, option in
                            Button {
                                color = option
                            } label: {
                                Circle()
                                    .fill(Color(hex: option) ?? .gray)
                                    .frame(width: 32, height: 32)
                                    .overlay {
                                        if option == color {
                                            Image(systemName: "checkmark").font(.footnote.bold()).foregroundStyle(.white)
                                        }
                                    }
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Color \(index + 1)")
                            .accessibilityAddTraits(option == color ? .isSelected : [])
                        }
                    }
                }
            }
            .navigationTitle(draft.board == nil ? "New board" : "Edit board")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { nameFocused = draft.board == nil }
        }
    }

    private func save() {
        do {
            try model.saveBoard(draft.board, name: name, color: color, adding: draft.entryId)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Which boards an entry is in.
struct EntryBoardsView: View {
    let model: HistoryModel
    let entry: EntrySummary
    @Environment(\.dismiss) private var dismiss
    @State private var members: Set<String> = []
    @State private var creating: BoardDraft?

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.boards) { board in
                    let isMember = members.contains(board.id)
                    Button {
                        model.setBoard(board, member: !isMember, entryId: entry.id)
                        members = model.boardIds(ofEntry: entry.id)
                    } label: {
                        HStack(spacing: 12) {
                            BoardDot(color: board.color)
                            Text(board.name)
                            Spacer()
                            if isMember { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isMember ? .isSelected : [])
                }
                Button("New board", systemImage: "plus") { creating = BoardDraft(entryId: entry.id) }
            }
            .navigationTitle("Add to boards")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(item: $creating) { BoardEditor(model: model, draft: $0) }
            .onChange(of: model.boards, initial: true) { members = model.boardIds(ofEntry: entry.id) }
        }
        .presentationDetents([.medium, .large])
    }
}
