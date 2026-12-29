import ClipletKit
import SwiftUI

/// A board's color.
public struct BoardDot: View {
    let color: String

    public init(color: String) { self.color = color }

    public var body: some View {
        Circle().fill(Color(hex: color) ?? .gray).frame(width: 14, height: 14).accessibilityHidden(true)
    }
}

/// What the editor starts from: an existing board, or a new one (optionally for an entry).
public struct BoardDraft: Identifiable {
    public let id = UUID()
    let board: Board?
    let entryId: String?

    public init(board: Board? = nil, entryId: String? = nil) {
        self.board = board
        self.entryId = entryId
    }
}

public struct BoardEditor: View {
    let model: HistoryModel
    let draft: BoardDraft
    let close: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var color: String
    @State private var error: String?
    @FocusState private var nameFocused: Bool

    /// `close`: takes it away, where it isn't in a sheet.
    public init(model: HistoryModel, draft: BoardDraft, close: (() -> Void)? = nil) {
        self.model = model
        self.draft = draft
        self.close = close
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

    #if os(macOS)
    /// Not a form with its own title and toolbar: it goes inside the panel.
    public var body: some View {
        VStack(spacing: 16) {
            Text(title).font(.headline)
            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .focused($nameFocused)
                .onSubmit(save)
                .frame(width: 300)
            HStack(spacing: 2) { swatches }
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Button("Cancel", action: finish)
                Button("Save", action: save).buttonStyle(.borderedProminent).disabled(isUnnamed)
            }
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { nameFocused = true }
    }
    #else
    public var body: some View {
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
                        swatches
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: finish) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(isUnnamed)
                }
            }
            .onAppear { nameFocused = draft.board == nil }
        }
    }
    #endif

    private var title: String { draft.board == nil ? "New board" : "Edit board" }
    private var isUnnamed: Bool { name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var swatches: some View {
        ForEach(Array(colors.enumerated()), id: \.element) { index, option in
            Button {
                color = option
            } label: {
                Circle()
                    .fill(Color(hex: option) ?? .gray)
                    .frame(width: Self.swatch, height: Self.swatch)
                    .overlay {
                        if option == color {
                            Image(systemName: "checkmark").font(.footnote.bold()).foregroundStyle(.white)
                        }
                    }
                    .frame(width: Self.swatch + 12, height: Self.swatch + 12)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Color \(index + 1)")
            .accessibilityAddTraits(option == color ? .isSelected : [])
        }
    }

    #if os(macOS)
    private static let swatch: CGFloat = 24
    #else
    private static let swatch: CGFloat = 32
    #endif

    private func finish() {
        if let close { close() } else { dismiss() }
    }

    private func save() {
        do {
            try model.saveBoard(draft.board, name: name, color: color, adding: draft.entryId)
            finish()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
