#if os(iOS)
import AVFoundation
import ClipletCloud
import SwiftUI

/// Reads the code that the Mac app shows with the camera. Nothing is saved: only the code's text is used.
struct CodeScanner: View {
    let found: (CloudConfig) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var camera = Camera.asking
    @State private var problem: String?

    private enum Camera { case asking, allowed, denied, missing }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Scan code")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .task { await ask() }
    }

    @ViewBuilder
    private var content: some View {
        switch camera {
        case .asking:
            Color.clear
        case .allowed:
            CameraView(read: read)
                .ignoresSafeArea()
                .accessibilityLabel("Camera")
                .overlay(alignment: .bottom) {
                    Text(problem ?? "On your Mac, open Cliplet's Settings → Cloud sync → Connect a phone.")
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .padding(16)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .padding()
                }
        case .denied:
            ContentUnavailableView {
                Label("Cliplet can't use the camera", systemImage: "camera")
            } description: {
                Text("Allow it in Settings, or go back and type the project URL and key.")
            } actions: {
                if let settings = URL(string: UIApplication.openSettingsURLString) {
                    Link("Open Settings", destination: settings).buttonStyle(.bordered)
                }
            }
        case .missing:
            ContentUnavailableView("No camera", systemImage: "camera",
                                   description: Text("Go back and type the project URL and key."))
        }
    }

    private func ask() async {
        guard AVCaptureDevice.default(for: .video) != nil else { return camera = .missing }
        camera = await AVCaptureDevice.requestAccess(for: .video) ? .allowed : .denied
    }

    private func read(_ text: String) {
        do {
            found(try CloudConfig(connectionCode: text))
            dismiss()
        } catch {
            guard problem != error.localizedDescription else { return }
            problem = error.localizedDescription
            AccessibilityNotification.Announcement(error.localizedDescription).post()
        }
    }
}

/// What the camera sees. `read` gets the text of each new QR code in view.
private struct CameraView: UIViewRepresentable {
    let read: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(read: read) }

    func makeUIView(context: Context) -> Preview {
        let view = Preview()
        view.preview.videoGravity = .resizeAspectFill
        view.preview.session = context.coordinator.session
        context.coordinator.start(view.preview)
        return view
    }

    func updateUIView(_ view: Preview, context: Context) {}

    static func dismantleUIView(_ view: Preview, coordinator: Coordinator) { coordinator.stop() }

    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let session = AVCaptureSession()
        private let read: (String) -> Void
        private let queue = DispatchQueue(label: "camera") // starting it takes a moment
        private var last: String?
        private var rotation: AVCaptureDevice.RotationCoordinator?
        private var observing: NSKeyValueObservation?

        init(read: @escaping (String) -> Void) { self.read = read }

        func start(_ preview: AVCaptureVideoPreviewLayer) {
            let output = AVCaptureMetadataOutput()
            guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input), session.canAddOutput(output) else { return }
            session.addInput(input)
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = output.availableMetadataObjectTypes.filter { $0 == .qr }
            // Upright however the device is held.
            let rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: preview)
            self.rotation = rotation
            observing = rotation.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak preview] rotation, _ in
                let angle = rotation.videoRotationAngleForHorizonLevelPreview
                DispatchQueue.main.async {
                    guard let connection = preview?.connection, connection.isVideoRotationAngleSupported(angle) else { return }
                    connection.videoRotationAngle = angle
                }
            }
            queue.async { [session] in session.startRunning() }
        }

        func stop() {
            observing = nil
            queue.async { [session] in session.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard let text = objects.lazy.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }).first,
                  text != last else { return }
            last = text
            read(text)
        }
    }
}
#endif
