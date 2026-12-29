import ClipletKit
import SwiftUI

/// Sends an entry to the cloud or gets it from there, or says where it is. Sending needs a
/// connected project: without one, `connect` leads to connecting it.
public struct EntryCloudButton: View {
    let entry: EntrySummary
    let model: HistoryModel
    let connect: () -> Void

    public init(entry: EntrySummary, model: HistoryModel, connect: @escaping () -> Void) {
        self.entry = entry
        self.model = model
        self.connect = connect
    }

    public var body: some View {
        let isConnected = model.cloud?.status.isConnected == true
        switch entry.syncStatus {
        case .localOnly:
            Button("Send to cloud", systemImage: "arrow.up.circle") {
                if isConnected { model.send(entry) } else { connect() }
            }
            .disabled(model.cloud == nil)
        case .pendingUpload:
            Button("Waiting to be sent", systemImage: "arrow.up.circle") {}.disabled(true)
        case .synced:
            Button("In the cloud", systemImage: "checkmark.circle") {}.disabled(true)
        case .remoteOnly where isConnected:
            Button("Download", systemImage: "arrow.down.circle") { Task { await model.download(entry) } }
        case .remoteOnly, .pendingDownload, .pendingRemoteDelete:
            EmptyView()
        }
    }
}

extension EntrySummary {
    /// Whether deleting it here may leave a copy elsewhere.
    var isInCloud: Bool {
        switch syncStatus {
        case .localOnly, .pendingUpload, .pendingRemoteDelete: false
        case .synced, .remoteOnly, .pendingDownload: true
        }
    }
}

/// Deletes entries. If one may have a copy elsewhere, it asks first, with `deleteConfirmation`.
public struct EntryDeleteButton: View {
    let entries: [EntrySummary]
    let model: HistoryModel
    @Binding var asking: [EntrySummary]

    public init(entries: [EntrySummary], model: HistoryModel, asking: Binding<[EntrySummary]>) {
        self.entries = entries
        self.model = model
        _asking = asking
    }

    public var body: some View {
        Button("Delete", systemImage: "trash", role: .destructive) {
            if entries.contains(where: \.isInCloud) { asking = entries } else { model.delete(entries) }
        }
        .disabled(entries.isEmpty)
    }
}

extension View {
    public func deleteConfirmation(_ asking: Binding<[EntrySummary]>, model: HistoryModel) -> some View {
        let count = asking.wrappedValue.count
        return confirmationDialog(count > 1 ? "Delete \(count) entries?" : "Delete this entry?", isPresented: Binding(
            get: { !asking.wrappedValue.isEmpty }, set: { if !$0 { asking.wrappedValue = [] } }
        ), titleVisibility: .visible, presenting: asking.wrappedValue) { entries in
            Button("Remove from this device") { model.delete(entries) }
            Button("Delete everywhere", role: .destructive) { model.delete(entries, everywhere: true) }
        } message: { entries in
            if entries.count > 1 {
                Text("\(entries.filter(\.isInCloud).count) of them are in the cloud. Deleting them everywhere also removes them from your other devices.")
            } else {
                Text("It is in the cloud. Deleting it everywhere also removes it from your other devices.")
            }
        }
    }

    /// A short message at the bottom, or the way to undo a deletion.
    public func banner(_ model: HistoryModel) -> some View { modifier(Banner(model: model)) }
}

private struct Banner: ViewModifier {
    let model: HistoryModel

    func body(content: Self.Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let message = model.banner {
                    capsule { Text(message).padding(.vertical, 10) }
                } else if !model.deleting.isEmpty {
                    capsule {
                        HStack(spacing: 0) {
                            Text(model.deletedMessage)
                            Button { model.undoDelete() } label: {
                                Text("Undo").fontWeight(.semibold).foregroundStyle(.tint)
                                    .fixedSize() // or it may break in two, a fraction of a point short
                                    .padding(.horizontal, 16)
                                    .frame(minHeight: Self.buttonHeight)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .keyboardShortcut("z", modifiers: .command)
                            .padding(.trailing, -16)
                        }
                    }
                }
            }
            .animation(.default, value: model.banner)
            .animation(.default, value: model.deleting.isEmpty)
    }

    private func capsule(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 16)
            .background(.regularMaterial, in: Capsule())
            .padding(.bottom, 24)
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    #if os(macOS)
    private static let buttonHeight: CGFloat = 36
    #else
    private static let buttonHeight: CGFloat = 44
    #endif
}

extension HistoryModel {
    /// The state of the cloud connection, for the button that leads to it. Not the `icloud` symbols:
    /// Apple allows those only for iCloud itself.
    public var cloudSymbol: String {
        guard let cloud, cloud.status.isConnected else { return "externaldrive.badge.plus" }
        if cloud.problem != nil { return "externaldrive.badge.exclamationmark" }
        return cloud.isSyncing ? "arrow.triangle.2.circlepath" : "externaldrive.badge.checkmark"
    }
}
