#if os(macOS)
import AppKit
import CoreImage.CIFilterBuiltins
import LocalAuthentication
import SwiftUI

/// The button that shows the code for connecting a phone. The code holds the secret key, so it takes
/// Touch ID or the Mac's password, and it goes away by itself.
struct ConnectPhoneSection: View {
    let cloud: CloudModel
    @State private var code: Shown?
    @State private var error: String?
    @State private var asking = false

    private struct Shown: Identifiable {
        let id = UUID()
        let image: CGImage
    }

    var body: some View {
        Section {
            Button("Connect a phone…", systemImage: "qrcode", action: show).disabled(asking)
                .sheet(item: $code) { ConnectionCodeSheet(image: $0.image) }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Shows a code for Cliplet on your iPhone to scan. It holds this project's secret key: anyone who scans or photographs it can read and delete everything in the project.")
                if let error { Text(error).foregroundStyle(.red) }
            }
        }
    }

    private func show() {
        asking = true
        error = nil
        Task {
            defer { asking = false }
            do {
                let context = LAContext()
                guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "show the code that connects a phone")
                else { return }
                guard let image = QRCode.image(try await cloud.connectionCode()) else { throw CocoaError(.featureUnsupported) }
                code = Shown(image: image)
            } catch LAError.userCancel, LAError.appCancel, LAError.systemCancel {
                // Changed their mind.
            } catch LAError.passcodeNotSet {
                error = "Set a password for this Mac first, in System Settings → Users & Groups."
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct ConnectionCodeSheet: View {
    let image: CGImage
    @Environment(\.dismiss) private var dismiss
    @State private var end = Date.now.addingTimeInterval(Self.time)

    static let time: TimeInterval = 60

    var body: some View {
        VStack(spacing: 16) {
            Text("Connect a phone").font(.headline)
            Text("In Cliplet on your iPhone, open Cloud sync and tap Scan code.")
            Image(decorative: image, scale: 1)
                .interpolation(.none) // sharp squares
                .resizable()
                .scaledToFit()
                .frame(width: 240, height: 240)
                .padding(16) // the white edge a scanner needs, also in dark mode
                .background(.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityElement()
                .accessibilityLabel("QR code that connects a phone")
            Label { Text("Don't share it or take a picture of it.") } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            HStack {
                Text("Goes away in \(Text(timerInterval: Date.now...max(end, .now), countsDown: true))")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 360)
        .task {
            try? await Task.sleep(for: .seconds(Self.time))
            if !Task.isCancelled { dismiss() }
        }
        // Not left behind on the screen when going to another app.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in dismiss() }
    }
}

enum QRCode {
    /// One pixel per square.
    static func image(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        return filter.outputImage.flatMap { CIContext().createCGImage($0, from: $0.extent) }
    }
}
#endif
