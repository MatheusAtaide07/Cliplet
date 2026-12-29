import ClipletKit
import Observation
import SwiftUI

/// The filters above the list. Empty means everything.
public struct Filters: Equatable {
    public var text = ""
    public var kind: Kind?
    public var date: DateFilter?
    public var boardId: String?
    public var deviceId: String?

    public init(boardId: String? = nil) { self.boardId = boardId }

    public var isActive: Bool { self != Filters() }

    /// The date range is worked out each time, so "Today" is right after midnight.
    var query: SearchQuery {
        let range = date?.range()
        return SearchQuery(text: text, kind: kind, boardId: boardId, deviceId: deviceId,
                           usedFrom: range?.from, usedTo: range?.to)
    }
}

/// The history list and the actions on it, the same in the iOS and Mac apps. Getting new content
/// in is up to each app.
@MainActor
@Observable
public final class HistoryModel {
    public private(set) var entries: [EntrySummary] = []
    public private(set) var boards: [Board] = []
    public private(set) var devices: [Device] = []
    public var filters = Filters()
    /// The connection to the cloud. Nil until the database is open.
    public private(set) var cloud: CloudModel?
    /// Set when the database can't be opened (e.g. the App Group entitlement is missing).
    public private(set) var openError: String?
    /// A short message shown at the bottom ("Copied", "Saved to Cliplet"…).
    public private(set) var banner: String?

    /// Nil until `start`, or when it can't be opened.
    @ObservationIgnored public private(set) var store: Store?
    @ObservationIgnored private let putOnClipboard: (ClipSource, Store) throws -> Void
    @ObservationIgnored private var bannerTask: Task<Void, Never>?

    /// `clipboard` puts an entry's stored content on the system clipboard.
    public init(clipboard: @escaping (ClipSource, Store) throws -> Void) {
        putOnClipboard = clipboard
    }

    /// Opens the history: the shared one, unless a test gives its own.
    public func start(_ own: Store? = nil) {
        guard store == nil else { return }
        do {
            let store = try own ?? Store.openShared(device: .current, observesSuspension: Self.isSuspended)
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

    /// iOS suspends apps in the background, macOS doesn't.
    #if os(iOS)
    private static let isSuspended = true
    #else
    private static let isSuspended = false
    #endif

    public func reload() {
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

    /// The file of an image entry, if it is on this device.
    public func imageURL(for entry: EntrySummary) -> URL? {
        entry.kind == .image ? entry.filePath.flatMap { store?.mediaURL($0) } : nil
    }

    public func board(_ id: String) -> Board? { boards.first { $0.id == id } }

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

    /// Puts an entry back on the clipboard and moves it to the top (Linux's `copy_entry`). If
    /// its content is only in the cloud, it is downloaded first. `whenCopied` runs if it worked.
    public func copy(_ entry: EntrySummary, whenCopied: @escaping () -> Void = {}) {
        guard entry.needsDownload else {
            if putBack(entry.id) { whenCopied() }
            return
        }
        Task {
            if await download(entry), putBack(entry.id) { whenCopied() }
        }
    }

    private func putBack(_ id: String) -> Bool {
        guard let store else { return false }
        do {
            guard let src = try store.clipSource(id: id) else {
                flash("This entry no longer exists")
                reload()
                return false
            }
            try putOnClipboard(src, store)
            try store.touch(id: id)
            reload()
            flash("Copied")
            return true
        } catch {
            flash(error.localizedDescription)
            return false
        }
    }

    /// Gets the content of an entry that is only in the cloud. Returns whether it is here now.
    @discardableResult
    public func download(_ entry: EntrySummary) async -> Bool {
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

    public func send(_ entry: EntrySummary) {
        if change({ try $0.queueUpload(id: entry.id) }) { flash("Sending to the cloud") }
    }

    public func delete(_ entry: EntrySummary, everywhere: Bool = false) {
        entries.removeAll { $0.id == entry.id }
        change { try $0.delete(id: entry.id, everywhere: everywhere) }
    }

    // MARK: - Boards

    /// Creates a board, or changes one, and puts `entry` in it if given.
    public func saveBoard(_ board: Board?, name: String, color: String, adding entryId: String? = nil) throws {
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

    public func deleteBoard(_ board: Board) {
        change { try $0.deleteBoard(id: board.id) }
    }

    public func setBoard(_ board: Board, member: Bool, entryId: String) {
        change { try $0.setBoard(board.id, member: member, entryId: entryId) }
    }

    public func boardIds(ofEntry id: String) -> Set<String> {
        Set((try? store?.entry(id: id))??.boardIds ?? [])
    }

    /// Shows a short message for two seconds.
    public func flash(_ message: String) {
        banner = message
        bannerTask?.cancel()
        bannerTask = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { banner = nil }
        }
    }
}
