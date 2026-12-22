import ClipletCloud
import ClipletKit
import SwiftUI

/// The cloud screen: ways to join a space, or the state of the one this device is in.
struct CloudView: View {
    let model: HistoryModel
    let cloud: CloudModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let code = cloud.status.unsavedRecoveryCode {
                    RecoveryCodeView(code: code) { await cloud.confirmRecoveryCodeSaved() }
                } else if cloud.status.isConnected {
                    SpaceView(model: model, cloud: cloud)
                } else {
                    JoinView(cloud: cloud)
                }
            }
            .navigationTitle("Cloud")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        // Joining or leaving starts over from the first screen. Otherwise the form that joined
        // stays on top, and hides the recovery code.
        .id(cloud.status.isConnected)
    }
}

// MARK: - Joining

private struct JoinView: View {
    let cloud: CloudModel

    var body: some View {
        List {
            Section {
                Text("Sync the entries you choose between your devices, through your own Supabase project. Content is encrypted on this device before it is sent.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
            }
            Section {
                NavigationLink {
                    ProjectForm(cloud: cloud, withRecoveryCode: false)
                } label: {
                    option("Set up a new space", "The first device, with a new Supabase project", "plus.circle")
                }
            }
            Section("Already using Cliplet on another device?") {
                NavigationLink {
                    ScanView(cloud: cloud)
                } label: {
                    option("Scan a pairing code", "On the other device: Cloud → Add a device", "qrcode.viewfinder")
                }
                NavigationLink {
                    ProjectForm(cloud: cloud, withRecoveryCode: true)
                } label: {
                    option("Use the recovery code", "When the other device isn't at hand", "key")
                }
            }
        }
    }

    private func option(_ title: String, _ detail: String, _ symbol: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: symbol)
        }
    }
}

/// The Supabase project's address, to create a space in it or to get back into one.
private struct ProjectForm: View {
    let cloud: CloudModel
    let withRecoveryCode: Bool
    @State private var url = ""
    @State private var key = ""
    @State private var code = ""
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        Form {
            Section {
                TextField("https://abcd1234.supabase.co", text: $url)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .accessibilityLabel("Project URL")
                TextField("Publishable key", text: $key, axis: .vertical)
                    .lineLimit(1...4)
                    .font(.body.monospaced())
                    .accessibilityLabel("Publishable key")
            } header: {
                Text("Supabase project")
            } footer: {
                Text(withRecoveryCode
                    ? "In the Supabase dashboard, open Connect to find both."
                    : "In the Supabase dashboard, open Connect to find both. Run Cliplet's SQL files in the project first.")
            }
            if withRecoveryCode {
                Section("Recovery code") {
                    TextField("XXXX-XXXX-…", text: $code, axis: .vertical)
                        .lineLimit(2...5)
                        .font(.body.monospaced())
                        .accessibilityLabel("Recovery code")
                }
            }
            Section {
                Button(action: submit) {
                    HStack {
                        Text(withRecoveryCode ? "Join" : "Set up")
                        Spacer()
                        if busy { ProgressView() }
                    }
                }
                .disabled(busy || url.isEmpty || key.isEmpty || (withRecoveryCode && code.isEmpty))
            } footer: {
                if let error { Text(error).foregroundStyle(.red) }
            }
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .navigationTitle(withRecoveryCode ? "Recovery code" : "New space")
        .interactiveDismissDisabled(busy)
    }

    private func submit() {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                let project = try ProjectConfig(url: url, apiKey: key)
                if withRecoveryCode {
                    let code = try RecoveryCode(parsing: code)
                    try await cloud.join { try await $0.recover(project, code: code) }
                } else {
                    try await cloud.join { try await $0.createSpace(project) }
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private struct ScanView: View {
    let cloud: CloudModel
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        QRScanner(isPaused: busy) { text in
            guard !busy else { return }
            busy = true
            Task {
                defer { busy = false }
                do {
                    let pairing = try PairingPayload(parsing: text)
                    try await cloud.join { try await $0.join(pairing) }
                } catch {
                    self.error = error.localizedDescription
                    try? await Task.sleep(for: .seconds(2)) // don't retry the same code at once
                }
            }
        }
        .ignoresSafeArea(edges: .bottom)
        .overlay(alignment: .bottom) {
            Group {
                if busy && error == nil {
                    ProgressView("Joining…")
                } else {
                    Text(error ?? "Point the camera at the code on your other device.")
                }
            }
            .multilineTextAlignment(.center)
            .padding()
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .padding()
        }
        .navigationTitle("Scan")
    }
}

private struct RecoveryCodeView: View {
    let code: String
    let done: () async -> Void
    @State private var copied = false

    /// Four groups per line, so it is easy to write down and check.
    private var rows: String {
        let groups = code.split(separator: "-")
        return stride(from: 0, to: groups.count, by: 4)
            .map { groups[$0..<min($0 + 4, groups.count)].joined(separator: "-") }
            .joined(separator: "\n")
    }

    var body: some View {
        Form {
            Section {
                Text(rows)
                    .font(.title3.monospaced())
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                    .padding(.vertical, 8)
                    .privacySensitive()
                Button(copied ? "Copied for 2 minutes" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    // Only on this device, and not for long: it opens everything.
                    UIPasteboard.general.setItems([["public.utf8-plain-text": code]], options: [
                        .localOnly: true, .expirationDate: Date(timeIntervalSinceNow: 120),
                    ])
                    copied = true
                }
            } header: {
                Text("Your recovery code")
            } footer: {
                Text("Keep it in a password manager or on paper. It gets you back in if you lose every paired device, and nobody can recover it for you. Anyone who has it can read your synced entries.")
            }
            Section {
                Button("I saved it") { Task { await done() } }
            }
        }
    }
}

// MARK: - Connected

private struct SpaceView: View {
    let model: HistoryModel
    let cloud: CloudModel
    @State private var confirming: Confirmation?
    @State private var message: String?
    @State private var busy = false

    private enum Confirmation: Equatable {
        case leave, newCode, remove(Device)
    }

    var body: some View {
        List {
            Section {
                LabeledContent("Project", value: cloud.status.project?.url.host() ?? "")
                LabeledContent("Last sync") {
                    if cloud.isSyncing {
                        ProgressView()
                    } else if let date = cloud.status.lastSync {
                        Text(date, format: .relative(presentation: .named))
                    } else {
                        Text("Never")
                    }
                }
                if let problem = cloud.problem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if !cloud.wasRemoved {
                    Button("Sync now") { Task { try? await cloud.syncNow() } }.disabled(cloud.isSyncing)
                }
            }
            if !cloud.wasRemoved {
                Section {
                    Toggle("Send new entries automatically",
                           isOn: Binding(get: { cloud.autoUpload }, set: { cloud.setAutoUpload($0) }))
                } footer: {
                    Text("When off, only the entries you send go to the cloud: swipe right on one, or hold it. Entries saved from the share sheet go up the next time you open Cliplet.")
                }
                Section("Devices") {
                    ForEach(model.devices) { device in
                        LabeledContent(device.name, value: device.isCurrent ? "This device" : device.platformLabel)
                            .swipeActions {
                                if !device.isCurrent {
                                    Button("Remove") { confirming = .remove(device) }.tint(.red)
                                }
                            }
                    }
                    NavigationLink("Add a device") { PairingView(model: model, cloud: cloud) }
                }
                Section {
                    Button("Create a new recovery code") { confirming = .newCode }
                }
            }
            Section {
                Button("Disconnect this device", role: .destructive) { confirming = .leave }
            } footer: {
                if let message { Text(message) }
            }
        }
        .disabled(busy)
        .confirmationDialog(title, isPresented: Binding(
            get: { confirming != nil }, set: { if !$0 { confirming = nil } }
        ), titleVisibility: .visible, presenting: confirming) { what in
            switch what {
            case .leave: Button("Disconnect", role: .destructive) { run { try await leave() } }
            case .newCode: Button("Create a new code") {
                run { try await cloud.space.newRecoveryCode(); await cloud.refresh() }
            }
            case .remove(let device): Button("Remove", role: .destructive) {
                run { try await cloud.space.remove(deviceId: device.id); await cloud.refresh() }
            }
            }
        } message: { what in
            switch what {
            case .leave: Text("Entries downloaded to this device stay here. Entries that are only in the cloud disappear from this device, and stay in the cloud.")
            case .newCode: Text("The current recovery code stops working.")
            case .remove: Text("It can no longer sync. Entries it has already downloaded stay on it.")
            }
        }
    }

    private var title: String {
        switch confirming {
        case .leave: "Disconnect this device?"
        case .newCode: "Create a new recovery code?"
        case .remove(let device): "Remove “\(device.name)”?"
        case nil: ""
        }
    }

    private func run(_ action: @escaping () async throws -> Void) {
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do { try await action() } catch { message = error.localizedDescription }
        }
    }

    private func leave() async throws {
        if try await !cloud.leave() {
            model.show("Disconnected. The cloud couldn't be reached, so remove this device from another one too.")
        }
    }
}

/// The QR code another device scans to join. It holds the space key, so it is only shown here.
private struct PairingView: View {
    let model: HistoryModel
    let cloud: CloudModel
    @State private var code: (text: String, expires: Date)?
    @State private var error: String?
    @State private var known: Set<String>?

    private var newDevice: Device? {
        known.flatMap { known in model.devices.first { !known.contains($0.id) } }
    }

    var body: some View {
        VStack(spacing: 20) {
            if let newDevice {
                ContentUnavailableView("\(newDevice.name) joined", systemImage: "checkmark.circle",
                                       description: Text("It now sees the entries you send to the cloud."))
            } else if let code, let image = QRCode.image(code.text) {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(16)
                    .background(.white, in: RoundedRectangle(cornerRadius: 16))
                    .frame(maxWidth: 340)
                    .privacySensitive()
                    .accessibilityLabel("Pairing code")
                Text("On the new device, open Cliplet → Cloud → Scan a pairing code.")
                    .multilineTextAlignment(.center)
                Text("Works once, until \(code.expires, format: .dateTime.hour().minute()). Don't share a photo of it: it gives access to your synced entries.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else if let error {
                ContentUnavailableView {
                    Label("Couldn't create a code", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try again") { Task { await create() } }.buttonStyle(.bordered)
                }
            } else {
                ProgressView()
            }
        }
        .padding()
        .frame(maxHeight: .infinity)
        .navigationTitle("Add a device")
        .task {
            known = Set(model.devices.map(\.id))
            // A fresh code whenever the current one runs out.
            while !Task.isCancelled {
                await create()
                guard let code else { return }
                try? await Task.sleep(for: .seconds(max(5, code.expires.timeIntervalSinceNow)))
            }
        }
    }

    private func create() async {
        error = nil
        do {
            code = try await cloud.space.pairingCode()
        } catch {
            code = nil
            self.error = error.localizedDescription
        }
    }
}
