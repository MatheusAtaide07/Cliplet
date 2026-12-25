import ClipletKit
import Observation
import SwiftUI
import UIKit

/// The "Copy to clipboard history" action in the share sheet. iOS doesn't let apps watch the
/// clipboard, so this is how content gets into the history: save what was shared to the shared
/// database, show a short confirmation, and close.
final class ActionViewController: UIViewController {
    private let state = SaveState()

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = UIUserInterfaceStyle(Theme.current.colorScheme) // the app's choice
        let host = UIHostingController(rootView: SavedView(state: state) { [weak self] in self?.finish() })
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)

        let items = extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem } ?? []
        let device = DeviceInfo.current
        Task {
            let outcome = await Self.save(items, device: device)
            state.phase = outcome
            if case .done = outcome {
                try? await Task.sleep(for: .seconds(1))
                finish()
            }
        }
    }

    /// Opens the shared store, saves everything and lets the database go before returning, so
    /// the extension holds no SQLite lock when iOS suspends it.
    private nonisolated static func save(_ items: [NSExtensionItem], device: DeviceInfo) async -> SaveState.Phase {
        let result: CaptureResult
        do {
            let store = try Store.openShared(device: device)
            result = await Capture(store: store, source: .shareSheet).ingest(extensionItems: items)
        } catch {
            return .failed(error.localizedDescription)
        }
        if result.saved > 0 || result.duplicates > 0 {
            ChangeSignal.post()
            return .done(result.message)
        }
        return .failed(result.failures.first ?? result.message)
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: nil)
    }
}

@MainActor
@Observable
final class SaveState {
    enum Phase: Equatable {
        case saving
        case done(String)
        case failed(String)
    }

    var phase: Phase = .saving
}

struct SavedView: View {
    let state: SaveState
    let done: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            switch state.phase {
            case .saving:
                ProgressView()
                    .controlSize(.large)
                Text("Saving…")
                    .font(.headline)
            case .done(let message):
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 48))
                    .foregroundStyle(.green)
                    .symbolEffect(.bounce, value: message)
                Text(message)
                    .font(.headline)
                    .multilineTextAlignment(.center)
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Button("Done", action: done)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        .animation(.default, value: state.phase)
    }
}
