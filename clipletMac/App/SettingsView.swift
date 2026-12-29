import ClipletKit
import ClipletUI
import ServiceManagement
import SwiftUI

enum SettingsTab: String {
    case general, cloud
    static let key = "settingsTab"
}

struct SettingsView: View {
    let model: HistoryModel
    let capture: ClipboardCapture
    @Binding var theme: Theme
    @AppStorage(SettingsTab.key) private var tab = SettingsTab.general

    var body: some View {
        TabView(selection: $tab) {
            GeneralSettings(model: model, capture: capture, theme: $theme)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsTab.general)
            Group {
                if let cloud = model.cloud {
                    CloudView(model: model, cloud: cloud, capture: capture)
                } else {
                    ContentUnavailableView("Can't open the history", systemImage: "exclamationmark.triangle",
                                           description: Text(model.openError ?? ""))
                }
            }
            .frame(width: 460, height: 460)
            .tabItem { Label("Cloud sync", systemImage: "externaldrive") }
            .tag(SettingsTab.cloud)
        }
    }
}

private struct GeneralSettings: View {
    let model: HistoryModel
    @Bindable var capture: ClipboardCapture
    @Binding var theme: Theme
    @State private var opensAtLogin = LoginItem.isOn
    @State private var needsApproval = LoginItem.needsApproval
    @State private var error: String?

    var body: some View {
        Form {
            Picker("Theme", selection: $theme) {
                ForEach(Theme.allCases) { Text($0.label).tag($0) }
            }
            if model.store != nil { RetentionPicker(model: model) }
            Section {
                Toggle("Open at login", isOn: Binding(get: { opensAtLogin }, set: setLogin))
                if needsApproval {
                    HStack {
                        Text("Allow Cliplet in System Settings to finish.").foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Settings") { SMAppService.openSystemSettingsLoginItems() }
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
                Toggle("Pause capturing", isOn: $capture.isPaused)
            } footer: {
                Text("Cliplet saves what you copy only while it is open. At login it starts in the menu bar, without showing its panel.")
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        // It may have been changed in System Settings meanwhile.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onAppear(perform: refresh)
    }

    private func setLogin(_ on: Bool) {
        do {
            try LoginItem.set(on)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        refresh()
    }

    private func refresh() {
        (opensAtLogin, needsApproval) = (LoginItem.isOn, LoginItem.needsApproval)
    }
}
