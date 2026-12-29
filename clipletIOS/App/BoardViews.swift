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
