import AppKit
import ClipletKit
import Observation

/// The history, and capturing into it what is copied on this Mac.
@MainActor
@Observable
final class HistoryModel {
    private(set) var entries: [EntrySummary] = []
    var searchText = ""
    /// Set when the database can't be opened or read.
    private(set) var error: String?
    /// A short message shown at the bottom ("Copied"…).
    private(set) var banner: String?
    /// Whether macOS lets Cliplet read what other apps copy without asking each time.
    private(set) var access = Access.allowed
    /// Stays on until turned off, also after a restart.
    var isPaused = UserDefaults.standard.bool(forKey: "paused") {
        didSet {
            UserDefaults.standard.set(isPaused, forKey: "paused")
            guard isPaused != oldValue else { return }
            isPaused ? watcher?.stop() : resume()
        }
    }

    enum Access { case allowed, asks, denied }

    @ObservationIgnored private var store: Store?
    @ObservationIgnored private var watcher: MacClipboardWatcher?
    @ObservationIgnored private var purgeTimer: Timer?
    @ObservationIgnored private var bannerTask: Task<Void, Never>?
    /// The save in progress, so that copies are saved in the order they were made.
    @ObservationIgnored private var saving: Task<Void, Never>?

    func start() {
        guard store == nil else { return }
        do {
            let store = try Store.openShared(device: .current)
            self.store = store
            try store.purgeExpired()
        } catch {
            self.error = error.localizedDescription
            return
        }
        reload()
        checkAccess()
        // The app stays open for weeks, so expired entries are looked for every hour (like the
        // Linux daemon does).
        purgeTimer = Timer.scheduledTimer(withTimeInterval: 60 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = try? self?.store?.purgeExpired()
                self?.reload()
            }
        }
        watcher = MacClipboardWatcher { [weak self] contents, isFirst in self?.save(contents, isFirst: isFirst) }
        if !isPaused { watcher?.start() }
    }

    func becameActive() {
        checkAccess()
        reload()
    }

    /// What was copied while paused stays out of the history.
    private func resume() {
        watcher?.skipCurrent()
        watcher?.start()
    }

    private func checkAccess() {
        guard #available(macOS 15.4, *) else { return }
        access = switch NSPasteboard.general.accessBehavior {
        case .alwaysAllow: .allowed
        case .alwaysDeny: .denied
        default: .asks
        }
    }

    /// Something already on the clipboard at launch doesn't move to the top if it is known.
    private func save(_ contents: MacClipboard.Contents, isFirst: Bool) {
        guard let store else { return }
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
            if let failure { flash("Couldn't save what you copied: \(failure)") }
            reload()
        }
    }

    func reload() {
        guard let store else { return }
        do {
            entries = try store.search(SearchQuery(text: searchText))
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func imageURL(for entry: EntrySummary) -> URL? {
        entry.kind == .image ? entry.filePath.flatMap { store?.mediaURL($0) } : nil
    }

    /// Puts an entry back on the clipboard and moves it to the top.
    func copy(_ entry: EntrySummary) {
        guard let store else { return }
        do {
            guard let source = try store.clipSource(id: entry.id) else {
                flash("This entry no longer exists")
                return reload()
            }
            try MacClipboard.put(source, store: store, on: .general)
            watcher?.skipCurrent()
            try store.touch(id: entry.id)
            reload()
            flash("Copied")
        } catch {
            flash(error.localizedDescription)
        }
    }

    func delete(_ entry: EntrySummary) {
        do {
            try store?.delete(id: entry.id)
        } catch {
            flash(error.localizedDescription)
        }
        reload()
    }

    private func flash(_ message: String) {
        banner = message
        bannerTask?.cancel()
        bannerTask = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { banner = nil }
        }
    }
}
