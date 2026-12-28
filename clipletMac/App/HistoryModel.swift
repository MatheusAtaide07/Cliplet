import ClipletKit
import Observation

/// The history list, read from the database in `Paths.dataDir()`.
@MainActor
@Observable
final class HistoryModel {
    private(set) var entries: [EntrySummary] = []
    var searchText = ""
    /// Set when the database can't be opened or read.
    private(set) var error: String?

    @ObservationIgnored private var store: Store?

    func start() {
        guard store == nil else { return }
        do {
            let store = try Store.openShared(device: .current)
            self.store = store
            try store.purgeExpired() // like the other apps at startup
        } catch {
            self.error = error.localizedDescription
        }
        reload()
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
}
