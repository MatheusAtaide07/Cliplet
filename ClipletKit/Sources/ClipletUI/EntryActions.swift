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
            Button("Send to database", systemImage: "icloud.and.arrow.up") {
                if isConnected { model.send(entry) } else { connect() }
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

    /// A short message at the bottom.
    public func banner(_ message: String?) -> some View {
        overlay(alignment: .bottom) {
            if let message {
                Text(message)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.default, value: message)
    }
}

extension HistoryModel {
    /// The state of the cloud connection, for the button that leads to it.
    public var cloudSymbol: String {
        guard let cloud, cloud.status.isConnected else { return "icloud.slash" }
        if cloud.problem != nil { return "exclamationmark.icloud" }
        return cloud.isSyncing ? "arrow.triangle.2.circlepath.icloud" : "icloud"
    }
}
