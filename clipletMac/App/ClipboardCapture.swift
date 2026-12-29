import AppKit
import ClipletKit
import ClipletUI
import Observation

/// Saves what is copied on this Mac into the history.
@MainActor
@Observable
final class ClipboardCapture {
    /// Whether macOS lets Cliplet read what other apps copy without asking each time.
    private(set) var access = Access.allowed
    /// Stays on until turned off, also after a restart.
    var isPaused = UserDefaults.standard.bool(forKey: "paused") {
        didSet {
            UserDefaults.standard.set(isPaused, forKey: "paused")
            guard isPaused != oldValue else { return }
            isPaused ? watcher?.stop() : resume()
            onPause()
        }
    }

    enum Access { case allowed, asks, denied }

    @ObservationIgnored var onPause: () -> Void = {}
    @ObservationIgnored private var model: HistoryModel?
    @ObservationIgnored private var watcher: MacClipboardWatcher?
    /// The save in progress, so that copies are saved in the order they were made.
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored private var activity: NSObjectProtocol?

    func start(_ model: HistoryModel) {
        self.model = model
        checkAccess()
        // Without this macOS slows the timers of apps with no window in view, and a copy replaced
        // soon by another would be missed. The Mac still goes to sleep as usual.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                         reason: "Watching the clipboard")
        watcher = MacClipboardWatcher { [weak self] contents, isFirst in self?.save(contents, isFirst: isFirst) }
        if !isPaused { watcher?.start() }
    }

    /// What was copied while paused stays out of the history.
    private func resume() {
        watcher?.skipCurrent()
        watcher?.start()
    }

    func checkAccess() {
        guard #available(macOS 15.4, *) else { return }
        access = switch NSPasteboard.general.accessBehavior {
        case .alwaysAllow: .allowed
        case .alwaysDeny: .denied
        default: .asks
        }
    }

    /// Something already on the clipboard at launch doesn't move to the top if it is known.
    private func save(_ contents: MacClipboard.Contents, isFirst: Bool) {
        guard let model, let store = model.store, !Self.isCloudKey(contents) else { return }
        let previous = saving
        saving = Task {
            await previous?.value
            let failure = await Task.detached(priority: .utility) { () -> String? in
                do {
                    for item in try MacClipboard.items(from: contents, store: store) {
                        _ = try store.ingest(item, source: .clipboard, touchDuplicates: !isFirst)
                    }
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            if let failure { model.flash("Couldn't save what you copied: \(failure)") }
            model.reload()
            model.cloud?.syncSoon() // new entries may be set to go up by themselves
        }
    }

    /// A Supabase secret key, copied to connect the cloud. Supabase doesn't mark it as private.
    private static func isCloudKey(_ contents: MacClipboard.Contents) -> Bool {
        guard case .text(let text) = contents else { return false }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("sb_secret_")
    }

    // MARK: - Putting on the clipboard

    /// Puts entries back, without capturing them again.
    func put(_ sources: [ClipSource], store: Store) throws {
        try MacClipboard.put(sources, store: store, on: .general)
        watcher?.skipCurrent()
    }

    func put(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        watcher?.skipCurrent()
    }
}
