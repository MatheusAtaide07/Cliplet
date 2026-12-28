import ClipletKit
import ClipletUI
import SwiftUI

/// The type, board, date and device filters, under the search field.
struct FilterBar: View {
    @Bindable var model: HistoryModel

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                if model.filters.isActive {
                    Button("Clear filters", systemImage: "xmark") { model.filters = Filters() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(ChipStyle(active: false))
                }
                chip("Type", value: model.filters.kind?.label, selection: $model.filters.kind) {
                    ForEach(Kind.allCases, id: \.self) { Label($0.label, systemImage: $0.symbol).tag(Kind?.some($0)) }
                }
                if !model.boards.isEmpty {
                    let board = model.filters.boardId.flatMap(model.board)
                    chip("Board", value: board?.name, color: board.flatMap { Color(hex: $0.color) },
                         selection: $model.filters.boardId) {
                        ForEach(model.boards) { Text($0.name).tag(String?.some($0.id)) }
                    }
                }
                chip("Date", value: model.filters.date?.label, selection: $model.filters.date) {
                    ForEach(DateFilter.allCases) { Text($0.label).tag(DateFilter?.some($0)) }
                }
                if model.devices.count > 1 {
                    chip("Device", value: model.devices.first { $0.id == model.filters.deviceId }?.name,
                         selection: $model.filters.deviceId) {
                        ForEach(model.devices) {
                            Text($0.isCurrent ? "\($0.name) (this device)" : "\($0.name) · \($0.platformLabel)")
                                .tag(String?.some($0.id))
                        }
                    }
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
        .scrollIndicators(.hidden)
        .animation(.default, value: model.filters)
    }

    private func chip<Value: Hashable, Options: View>(
        _ title: String, value: String?, color: Color? = nil, selection: Binding<Value?>,
        @ViewBuilder options: () -> Options
    ) -> some View {
        Menu {
            Picker(title, selection: selection) {
                Text("Any").tag(Value?.none)
                options()
            }
        } label: {
            HStack(spacing: 5) {
                if let color { Circle().fill(color).frame(width: 8, height: 8) }
                Text(value ?? title).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }
        }
        .buttonStyle(ChipStyle(active: value != nil))
        .accessibilityLabel(title)
        .accessibilityValue(value ?? "Any")
    }
}

private struct ChipStyle: ButtonStyle {
    let active: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(active ? .semibold : .regular))
            .foregroundStyle(active ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            .padding(.horizontal, 12)
            .frame(minHeight: 34)
            .background(active ? AnyShapeStyle(.tint.opacity(0.15)) : AnyShapeStyle(Color(.secondarySystemFill)), in: Capsule())
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}
