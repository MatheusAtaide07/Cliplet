import ClipletKit
import Observation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The filters above the list. Empty means everything.
struct Filters: Equatable {
    var text = ""
    var kind: Kind?
    var date: DateFilter?
    var boardId: String?
    var deviceId: String?

    var isActive: Bool { self != Filters() }

    /// The date range is worked out each time, so "Today" is right after midnight.
    var query: SearchQuery {
        let range = date?.range()
        return SearchQuery(text: text, kind: kind, boardId: boardId, deviceId: deviceId,
                           usedFrom: range?.from, usedTo: range?.to)
    }
}

/// The history list and the actions on it. Reads the shared database in the App Group
/// container, the same one the "Copy to clipboard history" extension writes to.
@MainActor
@Observable
final class HistoryModel {
    private(set) var entries: [EntrySummary] = []
    private(set) var boards: [Board] = []
    private(set) var devices: [Device] = []
    var filters = Filters()
    /// The space in the cloud. Nil until the database is open.
    private(set) var cloud: CloudModel?
    /// Set when the database can't be opened (e.g. the App Group entitlement is missing).
    private(set) var openError: String?
    /// A short message shown at the bottom ("Copied", "Saved to Cliplet"…).
    private(set) var banner: String?

    @ObservationIgnored private var store: Store?
    @ObservationIgnored private var bannerTask: Task<Void, Never>?
    @ObservationIgnored private var isActive = true

    func start() {
        guard store == nil else { return }
        do {
            let store = try Store.openShared(device: .current, observesSuspension: true)
            self.store = store
            openError = nil
            try store.purgeExpired() // like the Linux app at startup
            let cloud = CloudModel(store: store) { [weak self] in self?.reload() }
            self.cloud = cloud
            cloud.start()
        } catch {
            openError = error.localizedDescription
        }
        reload()
    }

    func reload() {
        guard let store else { return }
        do {
            boards = try store.boards()
            devices = try store.devices()
            // A board or device that is gone would leave an empty list with no visible reason.
            if let id = filters.boardId, !boards.contains(where: { $0.id == id }) { filters.boardId = nil }
            if let id = filters.deviceId, !devices.contains(where: { $0.id == id }) { filters.deviceId = nil }
            entries = try store.search(filters.query)
        } catch {
            flash(error.localizedDescription)
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            isActive = true
            ClipletDatabase.resume()
            reload() // pick up what the extension saved meanwhile
            cloud?.activate()
        case .background:
            isActive = false
            suspendWhenIdle()
        default:
            break
        }
    }

    /// Lets a running sync finish (iOS allows some seconds), then releases the database locks:
    /// iOS kills an app suspended while holding one in a shared container.
    private func suspendWhenIdle() {
        var background = UIBackgroundTaskIdentifier.invalid
        func end() {
            if !isActive { ClipletDatabase.suspend() }
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            background = .invalid
        }
        guard let cloud, cloud.isSyncing else {
            cloud?.deactivate()
            ClipletDatabase.suspend()
            return
        }
        background = UIApplication.shared.beginBackgroundTask(withName: "sync") {
            MainActor.assumeIsolated { end() } // out of time: the next sync picks it up
        }
        cloud.deactivate()
        Task {
            await cloud.waitUntilIdle()
            end()
        }
    }

    func mediaURL(for entry: EntrySummary) -> URL? {
        entry.filePath.flatMap { store?.mediaURL($0) }
    }

    func board(_ id: String) -> Board? { boards.first { $0.id == id } }

    /// Runs a change, shows what went wrong, reloads the list and lets the cloud know.
    @discardableResult
    private func change(_ body: (Store) throws -> Void) -> Bool {
        guard let store else { return false }
        var ok = true
        do {
            try body(store)
        } catch {
            flash(error.localizedDescription)
            ok = false
        }
        reload()
        cloud?.syncSoon()
        return ok
    }

    // MARK: - Entries

    /// The system Paste button handed us the clipboard's contents.
    func paste(_ providers: [NSItemProvider]) {
        guard let store else { return }
        Task {
            let result = await Capture(store: store, source: .clipboard).ingest(providers: providers)
            reload()
            flash(result.message)
            cloud?.syncSoon() // new entries may be set to go up by themselves
        }
    }

    /// Puts an entry back on the clipboard and moves it to the top (Linux's `copy_entry`). If
    /// its content is only in the cloud, it is downloaded first.
    func copy(_ entry: EntrySummary) {
        guard entry.needsDownload else { return putOnClipboard(entry.id) }
        Task {
            guard await download(entry) else { return }
            putOnClipboard(entry.id)
        }
    }

    private func putOnClipboard(_ id: String) {
        guard let store else { return }
        do {
            guard let src = try store.clipSource(id: id) else {
                flash("This entry no longer exists")
                reload()
                return
            }
            try Pasteboard.put(src, store: store)
            try store.touch(id: id)
            reload()
            flash("Copied")
        } catch {
            flash(error.localizedDescription)
        }
    }

    /// Gets the content of an entry that is only in the cloud. Returns whether it is here now.
    @discardableResult
    func download(_ entry: EntrySummary) async -> Bool {
        guard let store, let cloud else { return false }
        do {
            try store.queueDownload(id: entry.id)
            reload()
            flash("Downloading…")
            try await cloud.syncNow()
            let now = try store.entry(id: entry.id)
            if let now, !now.needsDownload {
                flash("Downloaded")
                return true
            }
            flash(now?.syncError ?? "This entry is no longer in the cloud")
        } catch {
            flash(error.localizedDescription)
        }
        return false
    }

    func send(_ entry: EntrySummary) {
        if change({ try $0.queueUpload(id: entry.id) }) { flash("Sending to the cloud") }
    }

    func delete(_ entry: EntrySummary, everywhere: Bool = false) {
        entries.removeAll { $0.id == entry.id }
        change { try $0.delete(id: entry.id, everywhere: everywhere) }
    }

    // MARK: - Boards

    /// Creates a board, or changes one, and puts `entry` in it if given.
    func saveBoard(_ board: Board?, name: String, color: String, adding entryId: String? = nil) throws {
        guard let store else { return }
        if let board {
            try store.updateBoard(id: board.id, name: name, color: color)
        } else {
            let id = try store.createBoard(name: name, color: color)
            if let entryId { try store.setBoard(id, member: true, entryId: entryId) }
        }
        reload()
        cloud?.syncSoon()
    }

    func deleteBoard(_ board: Board) {
        change { try $0.deleteBoard(id: board.id) }
    }

    func setBoard(_ board: Board, member: Bool, entryId: String) {
        change { try $0.setBoard(board.id, member: member, entryId: entryId) }
    }

    func boardIds(ofEntry id: String) -> Set<String> {
        Set((try? store?.entry(id: id))??.boardIds ?? [])
    }

    /// Shows a message from another screen.
    func show(_ message: String) { flash(message) }

    private func flash(_ message: String) {
        banner = message
        bannerTask?.cancel()
        bannerTask = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { banner = nil }
        }
    }
}

/// Writes an entry's stored content to the system clipboard: the exact stored bytes, so
/// pasting it back into Cliplet matches the existing entry instead of adding a duplicate.
enum Pasteboard {
    static func put(_ src: ClipSource, store: Store) throws {
        let pb = UIPasteboard.general
        if let text = src.textContent {
            pb.string = text
            return
        }
        guard let rel = src.filePath, let url = store.mediaURL(rel) else {
            throw ClipletError.invalidMediaPath
        }
        switch src.kind {
        case .text, .link, .color:
            // Text over inline_max_bytes, stored as a .txt file.
            pb.string = try String(contentsOf: url, encoding: .utf8)
        case .image:
            let data = try Data(contentsOf: url)
            let type = src.mimeType.flatMap { UTType(mimeType: $0) }
                ?? UTType(filenameExtension: url.pathExtension)
                ?? .data
            pb.setData(data, forPasteboardType: type.identifier)
        case .file, .unknown:
            // As a file, so apps that take attachments get it with its name.
            guard let provider = NSItemProvider(contentsOf: url) else { throw ClipletError.noContent }
            provider.suggestedName = src.fileName
            pb.setItemProviders([provider], localOnly: false, expirationDate: nil)
        }
    }
}
