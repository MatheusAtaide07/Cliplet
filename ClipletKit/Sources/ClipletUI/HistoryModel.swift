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
    /// Counts what was put back on the clipboard, for the haptic feedback.
    public private(set) var copies = 0
    /// The entries just deleted, while that can be undone. Until then they are only hidden, so their
    /// boards and files are still there, and nothing has gone to the cloud.
    public private(set) var deleting: [Deletion] = []
    /// The entries selected to copy or delete together, in the order they were selected. Nil when not
    /// selecting. A search or filter doesn't change it, so entries can be looked up one after the other.
    public private(set) var selection: [EntrySummary]?
    /// After how many days without use an entry is deleted. 0 = never.
    public private(set) var retentionDays = Int(Retention.defaultDays)

    public struct Deletion {
        let id: String
        let everywhere: Bool
        /// When it was last used, as stored: `entry` in a view may be older.
        let lastUsedAt: Int64
    }

    /// Nil until `start`, or when it can't be opened.
    @ObservationIgnored public private(set) var store: Store?
    @ObservationIgnored private let putOnClipboard: ([ClipSource], Store) throws -> Void
    @ObservationIgnored private var bannerTask: Task<Void, Never>?
    @ObservationIgnored private var deleteTask: Task<Void, Never>?

    /// `clipboard` puts the stored content of one or more entries on the system clipboard, in order.
    public init(clipboard: @escaping ([ClipSource], Store) throws -> Void) {
        putOnClipboard = clipboard
    }

    /// Opens the history: the shared one, unless a test gives its own.
    public func start(_ own: Store? = nil) {
        guard store == nil else { return }
        do {
            let store = try own ?? Store.openShared(device: .current, observesSuspension: Self.isSuspended)
            self.store = store
            openError = nil
            retentionDays = try store.retentionDays()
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
            // Copied or saved again meanwhile: it stays.
            let kept = try deleting.filter { try store.entry(id: $0.id).map { $0.lastUsedAt } ?? 0 > $0.lastUsedAt }.map(\.id)
            if !kept.isEmpty { deleting.removeAll { kept.contains($0.id) } }
            let hidden = Set(deleting.map(\.id))
            entries = try store.search(filters.query).filter { !hidden.contains($0.id) }
            // As they are now, without the ones that are gone.
            selection = try selection?.compactMap { hidden.contains($0.id) ? nil : try store.entry(id: $0.id) }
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
        copy([entry], whenCopied: whenCopied)
    }

    /// Several go on the clipboard together, in this order, and stop being selected.
    public func copy(_ entries: [EntrySummary], whenCopied: @escaping () -> Void = {}) {
        let ids = entries.map(\.id), missing = entries.filter(\.needsDownload)
        guard !missing.isEmpty else {
            if putBack(ids) { whenCopied() }
            return
        }
        Task {
            for entry in missing { guard await download(entry) else { return } }
            if putBack(ids) { whenCopied() }
        }
    }

    private func putBack(_ ids: [String]) -> Bool {
        guard let store, !ids.isEmpty else { return false }
        do {
            let sources = try ids.compactMap { try store.clipSource(id: $0) }
            guard sources.count == ids.count else {
                flash(ids.count == 1 ? "This entry no longer exists" : "Some of these entries no longer exist")
                reload()
                return false
            }
            try putOnClipboard(sources, store)
            try store.touch(ids: ids)
            selection = nil
            reload()
            flash(ids.count == 1 ? "Copied" : "Copied \(ids.count) entries")
            copies += 1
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

    // MARK: - Selecting

    public func startSelecting(_ entry: EntrySummary? = nil) { selection = entry.map { [$0] } ?? [] }

    public func stopSelecting() { selection = nil }

    /// Selects an entry after the others, or leaves it out again.
    public func toggleSelected(_ entry: EntrySummary) {
        if selectedPosition(entry) == nil {
            selection = (selection ?? []) + [entry]
        } else {
            selection?.removeAll { $0.id == entry.id }
        }
    }

    /// 1 for the first one selected. Nil if it isn't.
    public func selectedPosition(_ entry: EntrySummary) -> Int? {
        selection?.firstIndex { $0.id == entry.id }.map { $0 + 1 }
    }

    // MARK: - Deleting

    public func delete(_ entry: EntrySummary, everywhere: Bool = false) { delete([entry], everywhere: everywhere) }

    /// Hides entries, and deletes them when the time to undo that is over.
    public func delete(_ entries: [EntrySummary], everywhere: Bool = false) {
        finishDeleting()
        selection = nil
        deleting = entries.compactMap { entry in
            guard let now = try? store?.entry(id: entry.id) else { return nil } // gone already
            // One that isn't in the cloud may be sent there by a sync meanwhile. That copy goes too.
            return Deletion(id: entry.id, everywhere: everywhere || !entry.isInCloud, lastUsedAt: now.lastUsedAt)
        }
        guard !deleting.isEmpty else { return reload() }
        banner = nil
        reload()
        AccessibilityNotification.Announcement("\(deletedMessage). Undo is at the bottom of the screen.").post()
        deleteTask = Task { [weak self] in
            try? await Task.sleep(for: Self.undoTime)
            if !Task.isCancelled { self?.finishDeleting() }
        }
    }

    /// Whether it was just deleted, and that can still be undone.
    public func isDeleting(_ entry: EntrySummary) -> Bool { deleting.contains { $0.id == entry.id } }

    var deletedMessage: String { deleting.count == 1 ? "Deleted" : "Deleted \(deleting.count) entries" }

    public func undoDelete() {
        undoTimerOff()
        reload()
    }

    /// Deletes the entries waiting to be, without more time to undo it. Also for when the app goes away.
    public func finishDeleting() {
        guard !deleting.isEmpty else { return }
        let deletions = deleting
        undoTimerOff()
        change { store in
            for deletion in deletions {
                // Nil if it is gone already, for instance deleted by another device.
                guard let now = try store.entry(id: deletion.id), now.lastUsedAt <= deletion.lastUsedAt else { continue }
                try store.delete(id: deletion.id, everywhere: deletion.everywhere)
            }
        }
    }

    private func undoTimerOff() {
        deleteTask?.cancel()
        deleting = []
    }

    /// Longer for people who need more time to get to the button.
    private static var undoTime: Duration {
        #if os(iOS)
        let needsTime = UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
        #else
        let needsTime = NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled
        #endif
        return .seconds(needsTime ? 30 : 5)
    }

    // MARK: - Automatic cleanup

    /// How many entries keeping them for only `days` would delete right away.
    public func expiredCount(days: Int) -> Int { (try? store?.expiredCount(days: days)) ?? 0 }

    /// Changes how long unused entries are kept, and deletes the ones past it.
    public func setRetention(days: Int) {
        change {
            try $0.setRetentionDays(days)
            retentionDays = days
            try $0.purgeExpired()
        }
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

    /// Shows a short message for two seconds. VoiceOver says it, also over what it is saying then.
    public func flash(_ message: String) {
        banner = message
        var spoken = AttributedString(message)
        spoken.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(spoken).post()
        bannerTask?.cancel()
        bannerTask = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { banner = nil }
        }
    }
}
