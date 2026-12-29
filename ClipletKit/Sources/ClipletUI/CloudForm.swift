import ClipletCloud
import ClipletKit
import SwiftUI

/// Connects a Supabase project, or shows the state of the connected one.
public struct CloudForm: View {
    let model: HistoryModel
    let cloud: CloudModel
    let copy: (String) -> Void

    /// `copy` puts a text on the clipboard: the SQL that prepares a new project.
    public init(model: HistoryModel, cloud: CloudModel, copy: @escaping (String) -> Void) {
        self.model = model
        self.cloud = cloud
        self.copy = copy
    }

    public var body: some View {
        Group {
            if cloud.status.isConnected {
                ConnectedView(model: model, cloud: cloud)
            } else {
                ConnectView(cloud: cloud, copySetupSQL: copySetupSQL)
            }
        }
        .formStyle(.grouped)
        .banner(model)
    }

    /// The same file as the Linux app's, put in the app when it is built.
    private func copySetupSQL() {
        do {
            guard let url = Bundle.main.url(forResource: "setup", withExtension: "sql") else { throw CocoaError(.fileNoSuchFile) }
            copy(try String(contentsOf: url, encoding: .utf8))
            model.flash("Copied. Run it in Supabase's SQL Editor.")
        } catch {
            model.flash(error.localizedDescription)
        }
    }
}

private struct ConnectView: View {
    let cloud: CloudModel
    let copySetupSQL: () -> Void
    @State private var url = ""
    @State private var key = ""
    @State private var error: String?
    @State private var busy = false
    #if os(iOS)
    @State private var scanning = false
    @State private var scanned: CloudConfig?
    @State private var confirming = false
    #endif

    var body: some View {
        Form {
            #if os(iOS)
            Section {
                Button("Scan code", systemImage: "qrcode.viewfinder") { scanning = true }.disabled(busy)
            } footer: {
                Text("If Cliplet on your Mac is connected, open Settings → Cloud sync → Connect a phone there, and scan the code. Or enter the project yourself.")
            }
            #endif
            Section {
                TextField("https://abcd1234.supabase.co", text: $url)
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    #endif
                    .accessibilityLabel("Project URL")
                // Not a SecureField: iOS would offer to save the key in Passwords, which may sync it.
                TextField("Secret key (sb_secret_…)", text: $key)
                    #if os(iOS)
                    .keyboardType(.asciiCapable)
                    #endif
                    .accessibilityLabel("Secret key")
            } header: {
                Text("Your Supabase project")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("The same project and key as in Cliplet on your other devices. In a new project, first run Cliplet's setup SQL in its SQL Editor.")
                    Button("Copy setup SQL", action: copySetupSQL)
                        #if os(iOS)
                        .font(.subheadline)
                        .frame(minHeight: 44)
                        #endif
                }
            }
            Section {
                Button { connect(url: url, key: key) } label: {
                    HStack {
                        Text("Connect")
                        #if os(iOS)
                        Spacer()
                        #endif
                        if busy { ProgressView().controlSize(.small) }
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
        #if os(iOS)
        .textInputAutocapitalization(.never)
        // On the form: on a section, each of its rows would get them.
        .sheet(isPresented: $scanning, onDismiss: { confirming = scanned != nil }) {
            CodeScanner { scanned = $0 }
        }
        // Anyone can make a code, and what is sent goes to its project.
        .alert("Connect to this project?", isPresented: $confirming, presenting: scanned) { config in
            Button("Cancel", role: .cancel) { scanned = nil }
            Button("Connect") {
                scanned = nil
                connect(url: config.url, key: config.key)
            }
        } message: { config in
            Text("\(URL(string: config.url)?.host() ?? config.url)\n\nEntries you send go there. Only connect to a project of your own.")
        }
        #endif
        .autocorrectionDisabled()
        .interactiveDismissDisabled(busy)
    }

    private func connect(url: String, key: String) {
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
        Form {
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
                    Label { Text(problem) } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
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
                #if os(macOS)
                Text("When off, only the entries you send go to the cloud: right-click one to send it.")
                #else
                Text("When off, only the entries you send go to the cloud: hold one to send it. Entries saved from the share sheet go up the next time you open Cliplet.")
                #endif
            }
            #if os(macOS)
            if let url = cloud.status.projectURL, !CloudConfig.isLocal(url) { ConnectPhoneSection(cloud: cloud) }
            #endif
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
