import ClipletKit
import SwiftUI

/// The cloud screen: connect a Supabase project, or the state of the connected one.
struct CloudView: View {
    let model: HistoryModel
    let cloud: CloudModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if cloud.status.isConnected {
                    ConnectedView(model: model, cloud: cloud)
                } else {
                    ConnectView(cloud: cloud)
                }
            }
            .navigationTitle("Cloud")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

private struct ConnectView: View {
    let cloud: CloudModel
    @State private var url = ""
    @State private var key = ""
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        Form {
            Section {
                TextField("https://abcd1234.supabase.co", text: $url)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .accessibilityLabel("Project URL")
                // Not a SecureField: iOS would offer to save the key in Passwords, which may sync it.
                TextField("Secret key (sb_secret_…)", text: $key)
                    .keyboardType(.asciiCapable)
                    .accessibilityLabel("Secret key")
            } header: {
                Text("Your Supabase project")
            } footer: {
                Text("The same project and key as in Cliplet on your other devices. In a new project, first run Cliplet's setup SQL in the SQL Editor: on Linux, Settings → Cloud sync → Show setup SQL.")
            }
            Section {
                Button(action: connect) {
                    HStack {
                        Text("Connect")
                        Spacer()
                        if busy { ProgressView() }
                    }
                }
                .disabled(busy || url.isEmpty || key.isEmpty)
            } footer: {
                if let error {
                    Text(error).foregroundStyle(.red)
                } else {
                    Text("The key stays in this device's Keychain. Entries you send are stored in your project as they are, not encrypted by Cliplet.")
                }
            }
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .interactiveDismissDisabled(busy)
    }

    private func connect() {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                try await cloud.connect(url: url, key: key)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private struct ConnectedView: View {
    let model: HistoryModel
    let cloud: CloudModel
    @State private var disconnecting = false
    @State private var error: String?

    /// "2 to send · 1 failed", or nil when nothing is waiting.
    private var waiting: String? {
        let s = cloud.status
        let parts = [(s.pendingUploads, "to send"), (s.pendingDownloads, "to download"), (s.failed, "failed")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        List {
            Section {
                LabeledContent("Project", value: cloud.status.projectURL.flatMap { URL(string: $0)?.host() } ?? "")
                LabeledContent("Last sync") {
                    if cloud.isSyncing {
                        ProgressView()
                    } else if let date = cloud.status.lastSync {
                        Text(date, format: .relative(presentation: .named))
                    } else {
                        Text("Never")
                    }
                }
                if let waiting { LabeledContent("Entries", value: waiting) }
                if let problem = cloud.problem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                Button("Sync now") { Task { try? await cloud.syncNow(retryFailed: true) } }
                    .disabled(cloud.isSyncing)
            } footer: {
                if cloud.status.failed > 0 { Text("Sync now also tries the failed entries again.") }
            }
            Section {
                Toggle("Send new entries automatically",
                       isOn: Binding(get: { cloud.autoUpload }, set: { cloud.setAutoUpload($0) }))
            } footer: {
                Text("When off, only the entries you send go to the cloud: swipe right on one, or hold it. Entries saved from the share sheet go up the next time you open Cliplet.")
            }
            Section("Devices") {
                ForEach(model.devices) { device in
                    LabeledContent(device.name, value: device.isCurrent ? "This device" : device.platformLabel)
                }
            }
            Section {
                Button("Disconnect this device", role: .destructive) { disconnecting = true }
            } footer: {
                if let error { Text(error).foregroundStyle(.red) }
            }
        }
        .confirmationDialog("Disconnect this device?", isPresented: $disconnecting, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) {
                Task {
                    do { try await cloud.disconnect() } catch { self.error = error.localizedDescription }
                }
            }
        } message: {
            Text("It stops syncing and forgets the key. No entries are deleted, here or in the cloud, and you can connect again.")
        }
    }
}
