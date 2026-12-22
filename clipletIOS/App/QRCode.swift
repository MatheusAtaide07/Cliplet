import AVFoundation
import CoreImage.CIFilterBuiltins
import SwiftUI

enum QRCode {
    static func image(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "L" // on a screen, bigger squares help more than redundancy
        guard let output = filter.outputImage,
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: image)
    }
}

/// The camera, reporting the QR codes it sees.
struct QRScanner: View {
    let isPaused: Bool
    let found: (String) -> Void
    @State private var access = AVCaptureDevice.authorizationStatus(for: .video)

    var body: some View {
        Group {
            if AVCaptureDevice.default(for: .video) == nil {
                ContentUnavailableView("No camera", systemImage: "camera",
                                       description: Text("Use the recovery code to join instead."))
            } else if access == .authorized {
                Camera(isPaused: isPaused, found: found)
            } else if access == .notDetermined {
                Color.black
            } else {
                ContentUnavailableView {
                    Label("No access to the camera", systemImage: "camera")
                } description: {
                    Text("Allow it in Settings, or use the recovery code to join.")
                } actions: {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            if access == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .video)
                access = AVCaptureDevice.authorizationStatus(for: .video)
            }
        }
    }

    private struct Camera: UIViewRepresentable {
        let isPaused: Bool
        let found: (String) -> Void

        func makeCoordinator() -> Coordinator { Coordinator() }

        func makeUIView(context: Context) -> PreviewView {
            let view = PreviewView()
            view.preview.videoGravity = .resizeAspectFill
            view.preview.session = context.coordinator.session
            context.coordinator.start()
            return view
        }

        func updateUIView(_ view: PreviewView, context: Context) {
            context.coordinator.found = isPaused ? nil : found
        }

        static func dismantleUIView(_ view: PreviewView, coordinator: Coordinator) { coordinator.stop() }
    }

    private final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    private final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let session = AVCaptureSession()
        var found: ((String) -> Void)?
        private let queue = DispatchQueue(label: "cliplet.camera") // starting the camera blocks

        func start() {
            queue.async { [self] in
                guard session.inputs.isEmpty, let camera = AVCaptureDevice.default(for: .video),
                      let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else { return }
                session.addInput(input)
                let output = AVCaptureMetadataOutput()
                guard session.canAddOutput(output) else { return }
                session.addOutput(output)
                output.setMetadataObjectsDelegate(self, queue: .main)
                output.metadataObjectTypes = [.qr]
                session.startRunning()
            }
        }

        func stop() { queue.async { [self] in session.stopRunning() } }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            for case let code as AVMetadataMachineReadableCodeObject in objects {
                if let text = code.stringValue { found?(text) }
            }
        }
    }
}
