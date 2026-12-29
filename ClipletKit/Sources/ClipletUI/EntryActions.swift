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
            Button("Send to database", systemImage: "arrow.up.circle") {
                if isConnected { model.send(entry) } else { connect() }
            }
            .disabled(model.cloud == nil)
        case .pendingUpload:
            Button("Waiting to be sent", systemImage: "arrow.up.circle") {}.disabled(true)
        case .synced:
            Button("In the database", systemImage: "checkmark.circle") {}.disabled(true)
        case .remoteOnly where isConnected:
            Button("Download", systemImage: "arrow.down.circle") { Task { await model.download(entry) } }
        case .remoteOnly, .pendingDownload, .pendingRemoteDelete:
            EmptyView()
        }
    }
}

/// Deletes an entry. One that may have a copy elsewhere asks first, with `deleteConfirmation`.
public struct EntryDeleteButton: View {
    let entry: EntrySummary
    let model: HistoryModel
    @Binding var asking: EntrySummary?

    public init(entry: EntrySummary, model: HistoryModel, asking: Binding<EntrySummary?>) {
        self.entry = entry
        self.model = model
        _asking = asking
    }

    public var body: some View {
        Button("Delete", systemImage: "trash", role: .destructive) {
            switch entry.syncStatus {
            case .localOnly, .pendingUpload, .pendingRemoteDelete: model.delete(entry)
            case .synced, .remoteOnly, .pendingDownload: asking = entry
            }
        }
    }
}

extension View {
    public func deleteConfirmation(_ asking: Binding<EntrySummary?>, model: HistoryModel) -> some View {
        confirmationDialog("Delete this entry?", isPresented: Binding(
            get: { asking.wrappedValue != nil }, set: { if !$0 { asking.wrappedValue = nil } }
        ), titleVisibility: .visible, presenting: asking.wrappedValue) { entry in
            Button("Remove from this device") { model.delete(entry) }
            Button("Delete everywhere", role: .destructive) { model.delete(entry, everywhere: true) }
        } message: { _ in
            Text("It is in the cloud. Deleting it everywhere also removes it from your other devices.")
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
                } else if model.deleting != nil {
                    capsule {
                        HStack(spacing: 0) {
                            Text("Deleted")
                            Button { model.undoDelete() } label: {
                                Text("Undo").fontWeight(.semibold).foregroundStyle(.tint)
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
            .animation(.default, value: model.deleting != nil)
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
