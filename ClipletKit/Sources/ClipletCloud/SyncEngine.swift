import ClipletKit
import Foundation
import GRDB

/// What a pass did.
public struct SyncReport: Equatable, Sendable {
    public var uploaded = 0, updated = 0, deleted = 0, received = 0, downloaded = 0
    /// Items that couldn't go through in this pass.
    public var failed = 0
}

/// One sync pass between the local database and the cloud: a port of
/// clipletLinux/crates/sync/src/engine.rs, so both apps can share a project. In order:
/// 1. once: check the project is set up, register this device;
/// 2. push boards (new, edited, deleted);
/// 3. push entry deletes, then first uploads, then changes to uploaded entries (last use, boards);
/// 4. pull devices, boards and entries changed since the last pass (`sync_state` cursors);
/// 5. download the files of entries received from other devices.
///
/// No transaction is held across a network call. What the user does meanwhile is detected when
/// the result is written back, by comparing with what was sent.
///
/// `CloudError.rejected` concerns one item, which gets a `sync_error` and is skipped until the
/// user retries; any other error stops the pass and is thrown.
///
/// Different from Linux: entries removed from this device only (`HiddenEntries`) stay away.
actor SyncEngine {
    /// Rows asked for per request when pulling.
    static let page = 100
    /// Files up to this size are downloaded right away; larger ones wait until the user asks.
    static let autoDownloadMax: Int64 = 25 * 1024 * 1024

    private let store: Store
    private let api: SupabaseAPI
    private let onChange: @Sendable () -> Void
    private var db: any DatabaseWriter { store.writer }
    /// Setup checked and this device registered.
    private var ready = false
    private var deviceId = ""
    /// Devices known to exist in the cloud: entries can only reference those.
    private var remoteDevices: Set<String> = []
    private var report = SyncReport()

    init(store: Store, api: SupabaseAPI, onChange: @escaping @Sendable () -> Void) {
        self.store = store
        self.api = api
        self.onChange = onChange
    }

    /// A full pass. `retryFailed` first clears the errors of failed items, so they are tried
    /// again (the user pressed Sync now).
    func sync(retryFailed: Bool) async throws -> SyncReport {
        report = SyncReport()
        try await switchProjectIfNeeded()
        try await bringBackExpired()
        if retryFailed {
            try await db.write { db in
                try db.execute(sql: """
                    UPDATE entries SET sync_status = 'pending_download'
                     WHERE sync_status = 'remote_only' AND sync_error IS NOT NULL AND remote_path IS NOT NULL;
                    UPDATE entries SET sync_error = NULL WHERE sync_error IS NOT NULL;
                    """)
            }
        }
        do {
            try await pass()
        } catch let e as CloudError {
            switch e {
            case .auth, .setup: ready = false // check again next time
            default: break
            }
            throw e
        }
        return report
    }

    private func pass() async throws {
        if !ready {
            try await api.checkSetup()
            try await registerDevice()
            ready = true
        }
        try await pushBoards()
        try await pushEntryDeletes()
        try await pushUploads()
        try await pushChanges()
        try await pullDevices()
        try await pullBoards()
        try await pullEntries()
        onChange() // the previews, before the files
        try await downloadFiles()
        try await db.write { try Self.setState($0, "last_pull_at", String(nowMs())) }
    }

    /// The outcome of a call about one item. Any other failure is thrown and stops the pass.
    private enum Item<T> { case ok(T), refused(String) }

    private func item<T>(_ call: () async throws -> T) async throws -> Item<T> {
        do { return .ok(try await call()) } catch CloudError.rejected(let why) { return .refused(why) }
    }

    // MARK: - Project and device

    /// Connecting to another project makes everything that was synced local again.
    private func switchProjectIfNeeded() async throws {
        let project = api.config.url
        let files = try await db.write { db -> [String] in
            let previous = try Self.state(db, "project")
            if previous == project { return [] }
            let files = previous == nil ? [] : try ClipletDatabase.forgetCloud(db)
            try Self.setState(db, "project", project)
            return files
        }
        remove(files)
    }

    /// What the automatic cleanup removed from this device when it didn't keep cloud entries yet: reads
    /// all entries once more, which only adds the missing ones.
    private func bringBackExpired() async throws {
        try await db.write { db in
            guard try HiddenEntries.forgetExpired(db) else { return }
            try db.execute(sql: "DELETE FROM sync_state WHERE key = 'cursor:entries'")
        }
    }

    private func registerDevice() async throws {
        let device = try await db.read { try Self.localDevice($0, try ClipletDatabase.currentDeviceId($0)) }
        let stored: RemoteDevice
        do {
            stored = try await api.upsert(.devices, device)
        } catch CloudError.rejected(let why) {
            throw CloudError.setup("Can't register this device: \(why)")
        }
        try Self.checkNotRemoved(stored)
        deviceId = device.id
        remoteDevices.insert(device.id)
    }

    private static func checkNotRemoved(_ d: RemoteDevice) throws {
        if d.revoked_at != nil {
            throw CloudError.auth("This device was removed from your Cliplet cloud (revoked_at is set in its cliplet_devices row).")
        }
    }

    /// Makes sure an entry's device exists in the cloud before the entry is uploaded.
    private func ensureRemoteDevice(_ id: String) async throws {
        if remoteDevices.contains(id) { return }
        let device = try await db.read { try Self.localDevice($0, id) }
        _ = try await api.upsert(.devices, device)
        remoteDevices.insert(id)
    }

    // MARK: - Push

    private struct LocalBoard: Sendable { var row: RemoteBoard; var deleting: Bool }

    private func pushBoards() async throws {
        for b in try await db.read({ try Self.boardsToPush($0) }) { try await push(b) }
    }

    /// Pushes the boards among `ids` that aren't in the cloud yet (or have changes), so an entry
    /// never names a board other devices can't find. Returns false when one couldn't go.
    private func pushFirst(_ ids: [String]) async throws -> Bool {
        var ok = true
        for b in try await db.read({ try Self.boardsToPush($0) }) where ids.contains(b.row.id) {
            ok = try await push(b) && ok
        }
        return ok
    }

    /// Returns false when the cloud refused it.
    @discardableResult
    private func push(_ local: LocalBoard) async throws -> Bool {
        var board = local.row
        if local.deleting {
            board.deleted_at = nowMs()
            guard case .ok = try await item({ try await api.upsert(.boards, board) }) else {
                report.failed += 1
                return false
            }
            let id = board.id
            try await db.write {
                try $0.execute(sql: "DELETE FROM boards WHERE id = ? AND sync_status = 'pending_remote_delete'",
                               arguments: [id])
            }
            report.deleted += 1
            return true
        }
        guard case .ok(let stored) = try await item({ try await api.upsert(.boards, board) }) else {
            report.failed += 1
            return false
        }
        let sent = board
        if stored.deleted_at != nil { // another device deleted it first: that wins
            try await db.write { try Self.deleteBoard($0, sent.id) }
            return true
        }
        // Edited while uploading: stays dirty, so the new values go next time.
        let gone = try await db.write { db -> Bool in
            try db.execute(sql: """
                UPDATE boards SET sync_status = 'synced', remote_seq = ?,
                       dirty = CASE WHEN name = ? AND color = ? AND position = ? THEN 0 ELSE 1 END
                 WHERE id = ? AND sync_status IN ('pending_upload', 'synced')
                """, arguments: [stored.server_seq, sent.name, sent.color, sent.position, sent.id])
            return try db.changesCount == 0 && !Self.exists(db, "boards", sent.id)
        }
        if gone { // deleted here while it was being uploaded
            board.deleted_at = nowMs()
            _ = try await item { try await api.upsert(.boards, board) }
        }
        report.updated += 1
        return true
    }

    private func pushEntryDeletes() async throws {
        let rows = try await db.read { db in
            try Row.fetchAll(db, sql: "SELECT id, remote_path FROM entries WHERE sync_status = 'pending_remote_delete'")
                .map { (id: $0["id"] as String, object: $0["remote_path"] as String?) }
        }
        for row in rows {
            let refused = try await deleteRemote(row.id, object: row.object)
            try await db.write { db in
                if let refused {
                    try Self.setError(db, row.id, refused)
                } else {
                    try db.execute(sql: "DELETE FROM entries WHERE id = ? AND sync_status = 'pending_remote_delete'",
                                   arguments: [row.id])
                }
            }
            if refused == nil { report.deleted += 1 } else { report.failed += 1 }
        }
    }

    /// The file first: if the row went first and the file failed, nothing would point at the file
    /// any more. Returns why it was refused, if it was.
    private func deleteRemote(_ id: String, object: String?) async throws -> String? {
        if let object, case .refused(let why) = try await item({ try await api.deleteObject(object) }) { return why }
        let gone = ["deleted_at": nowMs()]
        if case .refused(let why) = try await item({ try await api.patch(entry: id, gone) }) { return why }
        return nil
    }

    private func pushUploads() async throws {
        let ids = try await db.read {
            try String.fetchAll($0, sql: """
                SELECT id FROM entries WHERE sync_status = 'pending_upload' AND sync_error IS NULL
                 ORDER BY last_used_at
                """)
        }
        for id in ids {
            switch try await upload(id) {
            case .ok(true): report.uploaded += 1
            case .ok(false): break
            case .refused(let why):
                try await db.write { try Self.setError($0, id, why) }
                report.failed += 1
            }
            onChange()
        }
    }

    /// Uploads one entry. `.ok(false)` when it changed meanwhile and there was nothing to do.
    private func upload(_ id: String) async throws -> Item<Bool> {
        guard let (local, filePath) = try await db.read({ try Self.outgoing($0, id) }) else { return .ok(false) }
        var row = local
        try await ensureRemoteDevice(row.device_id)

        if let rel = filePath {
            guard let file = store.mediaURL(rel) else { return .refused("Invalid media path.") }
            guard FileManager.default.fileExists(atPath: file.path) else {
                return .refused("The file of this entry is missing.")
            }
            let name = Self.objectName(id, rel), mime = row.mime_type ?? "application/octet-stream"
            if case .refused(let why) = try await item({ try await api.putObject(name, file: file, mimeType: mime) }) {
                return .refused(why)
            }
            row.storage_path = name
        }

        row.board_ids = try await db.read { try Self.linkedBoards($0, id) }
        if try await !pushFirst(row.board_ids) {
            // Sent without the boards that couldn't go; the entry stays dirty for them.
            row.board_ids = try await db.read { try Self.linkedBoards($0, id, onlySynced: true) }
        }
        let sent = row
        let stored: RemoteEntry
        switch try await item({ try await api.upsert(.entries, sent) }) {
        case .ok(let s): stored = s
        case .refused(let why): return .refused(why)
        }
        if stored.deleted_at != nil { // deleted by another device: deleted here too
            try await deleteLocally(id)
            return .ok(false)
        }
        let stillHere = try await db.write { db -> Bool in
            let status = try String.fetchOne(db, sql: "SELECT sync_status FROM entries WHERE id = ?", arguments: [id])
            guard let status else { return false }
            if status == "pending_upload" {
                let dirty = try Self.linkedBoards(db, id) != sent.board_ids
                try db.execute(sql: """
                    UPDATE entries SET sync_status = 'synced', remote_seq = ?, remote_last_used_at = ?,
                           remote_path = ?, sync_error = NULL, dirty = ?
                     WHERE id = ?
                    """, arguments: [stored.server_seq, stored.last_used_at, sent.storage_path, dirty, id])
            } else { // being deleted meanwhile: the delete needs to know about the file
                try db.execute(sql: "UPDATE entries SET remote_path = ? WHERE id = ?", arguments: [sent.storage_path, id])
            }
            return true
        }
        if !stillHere { // deleted here while uploading: delete the cloud copy too
            _ = try await deleteRemote(id, object: sent.storage_path)
            return .ok(false)
        }
        return .ok(true)
    }

    private func pushChanges() async throws {
        let rows = try await db.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, last_used_at, text_content IS NOT NULL OR file_path IS NOT NULL AS has_content
                  FROM entries
                 WHERE sync_status IN ('synced', 'remote_only', 'pending_download')
                   AND (dirty = 1 OR last_used_at > coalesce(remote_last_used_at, 0))
                """)
                .map { (id: $0["id"] as String, used: $0["last_used_at"] as Int64, hasContent: $0["has_content"] as Bool) }
        }
        for (id, used, hasContent) in rows {
            var boards = try await db.read { try Self.linkedBoards($0, id) }
            if try await !pushFirst(boards) {
                boards = try await db.read { try Self.linkedBoards($0, id, onlySynced: true) }
            }
            let patch = EntryPatch(last_used_at: used, board_ids: boards)
            guard case .ok(let stored) = try await item({ try await api.patch(entry: id, patch) }) else {
                report.failed += 1
                continue
            }
            if let s = stored, s.deleted_at == nil {
                try await db.write { db in
                    let still = try Self.linkedBoards(db, id) == patch.board_ids
                    try db.execute(sql: """
                        UPDATE entries SET remote_seq = :seq, last_used_at = max(last_used_at, :used),
                               remote_last_used_at = max(coalesce(remote_last_used_at, 0), :used),
                               dirty = CASE WHEN :still THEN 0 ELSE dirty END
                         WHERE id = :id
                        """, arguments: ["seq": s.server_seq, "used": s.last_used_at, "still": still, "id": id])
                }
                report.updated += 1
            } else if stored == nil && hasContent { // gone from the cloud (tables emptied?): upload it again
                try await db.write {
                    try $0.execute(sql: """
                        UPDATE entries SET sync_status = 'pending_upload', remote_seq = NULL,
                               remote_last_used_at = NULL, remote_path = NULL, dirty = 0
                         WHERE id = ?
                        """, arguments: [id])
                }
            } else { // deleted by another device, or it only ever existed in the cloud
                try await deleteLocally(id)
            }
        }
    }

    // MARK: - Pull

    /// Pages through what changed since the cursor. `apply` runs in one transaction with the
    /// cursor's move and returns media files to delete once it commits.
    private func pull<T: Decodable & Sendable>(
        _ table: SupabaseAPI.Table, seq: @Sendable (T) -> Int64,
        prepare: ([T]) async throws -> [RemoteDevice] = { _ in [] },
        apply: @escaping @Sendable (Database, T, _ files: inout [String]) throws -> Bool
    ) async throws -> Int {
        let key = "cursor:\(table.rawValue.dropFirst("cliplet_".count))"
        var received = 0
        while true {
            let after = try await db.read { try Self.state($0, key).flatMap { Int64($0) } ?? 0 }
            let rows: [T] = try await api.rows(table, after: after, limit: Self.page)
            guard let last = rows.last.map(seq) else { return received }
            let devices = try await prepare(rows)
            let (new, files) = try await db.write { db -> (Int, [String]) in
                var new = 0, files: [String] = []
                for d in devices { try Self.upsertLocal(db, d) }
                for row in rows where try apply(db, row, &files) { new += 1 }
                try Self.setState(db, key, String(last))
                return (new, files)
            }
            remove(files)
            received += new
            if rows.count < Self.page { return received }
        }
    }

    private func pullDevices() async throws {
        let me = deviceId
        var seen: [String] = []
        _ = try await pull(.devices, seq: { (d: RemoteDevice) in d.server_seq }, prepare: { rows in
            seen += rows.map(\.id)
            for d in rows where d.id == me { try Self.checkNotRemoved(d) }
            return []
        }, apply: { db, d, _ in
            if d.id == me {
                try db.execute(sql: "UPDATE devices SET remote_seq = ? WHERE id = ?", arguments: [d.server_seq, d.id])
            } else {
                try Self.upsertLocal(db, d)
            }
            return false
        })
        remoteDevices.formUnion(seen)
    }

    private func pullBoards() async throws {
        _ = try await pull(.boards, seq: { (b: RemoteBoard) in b.server_seq }, apply: { db, b, _ in
            try Self.apply(db, b)
            return false
        })
    }

    private func pullEntries() async throws {
        let store = store
        report.received += try await pull(.entries, seq: { (e: RemoteEntry) in e.server_seq }, prepare: { rows in
            // Entries can only point at devices this database knows. Fetched before the
            // transaction, which must not wait on the network.
            let wanted = Set(rows.filter { $0.deleted_at == nil }.map(\.device_id))
            let known = try await self.db.read { try Set(String.fetchAll($0, sql: "SELECT id FROM devices")) }
            var missing: [RemoteDevice] = []
            for id in wanted.subtracting(known) {
                missing.append(try await self.api.device(id: id)
                    ?? RemoteDevice(id: id, name: "Unknown device", platform: "linux"))
            }
            return missing
        }, apply: { db, e, files in try Self.apply(db, e, store, &files) })
    }

    // MARK: - Files

    private func downloadFiles() async throws {
        let rows = try await db.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, remote_path, content_hash FROM entries
                 WHERE sync_status = 'pending_download' AND sync_error IS NULL
                 ORDER BY last_used_at DESC
                """)
                .map { (id: $0["id"] as String, object: $0["remote_path"] as String?, hash: $0["content_hash"] as String) }
        }
        for (id, object, hash) in rows {
            guard let object else {
                try await downloadFailed(id, "No file in the cloud for this entry.")
                continue
            }
            let tmp: URL
            switch try await item({ try await api.getObject(object) }) {
            case .ok(let file): tmp = file
            case .refused(let why):
                try await downloadFailed(id, "Download failed: \(why)")
                continue
            }
            defer { try? FileManager.default.removeItem(at: tmp) } // no-op once moved
            guard try Self.hash(of: tmp) == hash else {
                try await downloadFailed(id, "The downloaded file doesn't match the entry (damaged or replaced in the cloud).")
                continue
            }
            let rel = Self.localName(id, object)
            guard let dest = store.mediaURL(rel) else { throw ClipletError.invalidMediaPath }
            try? FileManager.default.removeItem(at: dest) // left by a pass that was cut short
            try FileManager.default.moveItem(at: tmp, to: dest)
            let kept = try await db.write { db in
                try db.execute(sql: """
                    UPDATE entries SET file_path = ?, sync_status = 'synced', sync_error = NULL
                     WHERE id = ? AND sync_status = 'pending_download'
                    """, arguments: [rel, id])
                return db.changesCount > 0
            }
            if kept { report.downloaded += 1 } else { remove([rel]) } // deleted while downloading
            onChange()
        }
    }

    /// Stops retrying: the entry stays in the cloud only, with the reason, until the user asks.
    private func downloadFailed(_ id: String, _ why: String) async throws {
        try await db.write {
            try $0.execute(sql: """
                UPDATE entries SET sync_status = 'remote_only', sync_error = ?
                 WHERE id = ? AND sync_status = 'pending_download'
                """, arguments: [why, id])
        }
        report.failed += 1
    }

    private static func hash(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = ContentHasher()
        while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty { hasher.update(chunk) }
        return hasher.finish()
    }

    private func remove(_ files: [String]) {
        for rel in files { Entries.removeMedia(dataDir: store.dataDir, rel: rel) }
    }

    private func deleteLocally(_ id: String) async throws {
        let file = try await db.write {
            try Optional<String>.fetchAll($0, sql: "DELETE FROM entries WHERE id = ? RETURNING file_path", arguments: [id])
        }
        remove(file.compactMap { $0 })
    }

    /// The extension of a file name, if it is short and plain (letters and digits only).
    private static func plainExtension(_ name: String) -> String? {
        guard let dot = name.lastIndex(of: ".") else { return nil }
        let ext = name[name.index(after: dot)...]
        let plain = !ext.isEmpty && ext.count <= 10 && ext.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return plain ? String(ext) : nil
    }

    /// Name of an entry's file in the bucket: `<entry id>.<ext>`, always a safe name.
    static func objectName(_ id: String, _ rel: String) -> String {
        plainExtension(rel).map { "\(id).\($0)" } ?? id
    }

    /// Where a downloaded file goes: `media/<entry id>.<ext>`, never a name chosen by the cloud.
    static func localName(_ id: String, _ object: String) -> String {
        let safe = id.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        return "\(Paths.mediaDir)/" + (plainExtension(object).map { "\(safe).\($0)" } ?? safe)
    }
}

// MARK: - Local database

extension SyncEngine {
    static func state(_ db: Database, _ key: String) throws -> String? {
        try String.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [key])
    }

    static func setState(_ db: Database, _ key: String, _ value: String) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO sync_state (key, value) VALUES (?, ?)", arguments: [key, value])
    }

    private static func setError(_ db: Database, _ id: String, _ message: String) throws {
        try db.execute(sql: "UPDATE entries SET sync_error = ? WHERE id = ?", arguments: [message, id])
    }

    private static func exists(_ db: Database, _ table: String, _ id: String) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM \(table) WHERE id = ?)", arguments: [id]) ?? false
    }

    private static func localDevice(_ db: Database, _ id: String) throws -> RemoteDevice {
        guard let row = try Row.fetchOne(db, sql: "SELECT id, name, platform FROM devices WHERE id = ?", arguments: [id])
        else { throw ClipletError.noCurrentDevice }
        return RemoteDevice(id: row["id"], name: row["name"], platform: row["platform"])
    }

    private static func upsertLocal(_ db: Database, _ d: RemoteDevice) throws {
        try db.execute(sql: """
            INSERT INTO devices (id, name, platform, revoked_at, remote_seq) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET name = excluded.name, platform = excluded.platform,
                                          revoked_at = excluded.revoked_at, remote_seq = excluded.remote_seq
            """, arguments: [d.id, d.name, d.platform, d.revoked_at, d.server_seq])
    }

    /// Boards of an entry that are in the cloud, or (unless `onlySynced`) going there. Sorted.
    private static func linkedBoards(_ db: Database, _ entryId: String, onlySynced: Bool = false) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT eb.board_id FROM entry_boards eb JOIN boards b ON b.id = eb.board_id
             WHERE eb.entry_id = ? AND (b.sync_status = 'synced' OR (? AND b.sync_status = 'pending_upload'))
             ORDER BY eb.board_id
            """, arguments: [entryId, !onlySynced])
    }

    /// Boards with something to push: new, changed or deleted.
    private static func boardsToPush(_ db: Database) throws -> [LocalBoard] {
        try Row.fetchAll(db, sql: """
            SELECT id, name, color, position, created_at, updated_at, sync_status FROM boards
             WHERE sync_status IN ('pending_upload', 'pending_remote_delete') OR dirty = 1
            """).map {
            LocalBoard(row: RemoteBoard(id: $0["id"], name: $0["name"], color: $0["color"], position: $0["position"],
                                        created_at: $0["created_at"], updated_at: $0["updated_at"]),
                       deleting: $0["sync_status"] == "pending_remote_delete")
        }
    }

    /// What an upload sends, and the entry's file if it has one.
    private static func outgoing(_ db: Database, _ id: String) throws -> (RemoteEntry, String?)? {
        try Row.fetchOne(db, sql: "SELECT * FROM entries WHERE id = ? AND sync_status = 'pending_upload'", arguments: [id])
            .map { r in
                (RemoteEntry(id: r["id"], device_id: r["device_id"], kind: r["kind"], source: r["source"],
                             created_at: r["created_at"], last_used_at: r["last_used_at"],
                             content_hash: r["content_hash"], preview_text: r["preview_text"],
                             text_content: r["text_content"], storage_path: nil, file_name: r["file_name"],
                             mime_type: r["mime_type"], byte_size: r["byte_size"], board_ids: []),
                 r["file_path"])
            }
    }

    /// Sets an entry's boards to the ones in `ids` this database knows, without flagging it for
    /// upload: the cloud already has this list.
    private static func replaceLinks(_ db: Database, _ entryId: String, _ ids: [String], addedAt: Int64) throws {
        try db.execute(sql: "DELETE FROM entry_boards WHERE entry_id = ?", arguments: [entryId])
        for id in ids {
            try db.execute(sql: """
                INSERT OR IGNORE INTO entry_boards (entry_id, board_id, added_at)
                SELECT ?, id, ? FROM boards WHERE id = ? AND sync_status <> 'pending_remote_delete'
                """, arguments: [entryId, addedAt, id])
        }
        try db.execute(sql: "UPDATE entries SET dirty = 0 WHERE id = ?", arguments: [entryId]) // set by the triggers
    }

    /// Deletes a board that was deleted in the cloud. The entries in it keep their `dirty` flag
    /// as it was: the cloud already has their new board lists.
    private static func deleteBoard(_ db: Database, _ id: String) throws {
        let clean = try String.fetchAll(db, sql: """
            SELECT e.id FROM entry_boards eb JOIN entries e ON e.id = eb.entry_id
             WHERE eb.board_id = ? AND e.dirty = 0
            """, arguments: [id])
        try db.execute(sql: "DELETE FROM boards WHERE id = ?", arguments: [id])
        for e in clean { try db.execute(sql: "UPDATE entries SET dirty = 0 WHERE id = ?", arguments: [e]) }
    }

    private static func apply(_ db: Database, _ b: RemoteBoard) throws {
        let local = try Row.fetchOne(db, sql: "SELECT sync_status, dirty, remote_seq FROM boards WHERE id = ?", arguments: [b.id])
        if let seq = local?["remote_seq"] as Int64?, seq >= b.server_seq { return } // our own write, or older
        if b.deleted_at != nil {
            if local != nil { try deleteBoard(db, b.id) }
            return
        }
        guard let local else {
            try db.execute(sql: """
                INSERT INTO boards (id, name, color, position, created_at, updated_at, sync_status, dirty, remote_seq)
                VALUES (?, ?, ?, ?, ?, ?, 'synced', 0, ?)
                """, arguments: [b.id, b.name, b.color, b.position, b.created_at, b.updated_at, b.server_seq])
            return
        }
        // Changed here too, or being deleted here: ours goes up next and wins.
        if local["dirty"] == true || local["sync_status"] == "pending_remote_delete" { return }
        try db.execute(sql: """
            UPDATE boards SET name = ?, color = ?, position = ?, updated_at = ?, sync_status = 'synced', remote_seq = ?
             WHERE id = ?
            """, arguments: [b.name, b.color, b.position, b.updated_at, b.server_seq, b.id])
        try db.execute(sql: "UPDATE boards SET dirty = 0 WHERE id = ?", arguments: [b.id]) // set by the edit trigger
    }

    /// Applies one received entry. Returns true when it is new here. Files to delete once the
    /// transaction commits are added to `files`.
    private static func apply(_ db: Database, _ e: RemoteEntry, _ store: Store, _ files: inout [String]) throws -> Bool {
        let here = try Row.fetchOne(db, sql: "SELECT sync_status, dirty, remote_seq, file_path FROM entries WHERE id = ?",
                                    arguments: [e.id])
        if let seq = here?["remote_seq"] as Int64?, seq >= e.server_seq { return false } // our own write, or older

        if e.deleted_at != nil {
            if let here {
                try db.execute(sql: "DELETE FROM entries WHERE id = ?", arguments: [e.id])
                if let file = here["file_path"] as String? { files.append(file) }
            }
            try HiddenEntries.unhide(db, id: e.id) // nothing left to hide
            return false
        }

        if let here {
            let status: String = here["sync_status"]
            if status == "pending_remote_delete" { return false }
            try db.execute(sql: """
                UPDATE entries SET last_used_at = max(last_used_at, :used),
                       remote_last_used_at = max(coalesce(remote_last_used_at, 0), :used),
                       remote_seq = :seq, sync_status = :status, remote_path = coalesce(remote_path, :path)
                 WHERE id = :id
                """, arguments: ["used": e.last_used_at, "seq": e.server_seq, "path": e.storage_path, "id": e.id,
                                 "status": status == "pending_upload" ? "synced" : status])
            if here["dirty"] == false { try replaceLinks(db, e.id, e.board_ids, addedAt: e.last_used_at) }
            return false
        }

        if try HiddenEntries.isHidden(db, id: e.id) { return false } // the user removed it from this device
        if e.text_content == nil && e.storage_path == nil { return false } // no content: can't be used

        // New here. The same content saved on this device and not yet in the cloud is merged into
        // it, so it doesn't show twice: its boards and last use carry over, its file is reused.
        let twin = try Row.fetchOne(db, sql: """
            SELECT id, last_used_at, file_path FROM entries
             WHERE content_hash = ? AND sync_status IN ('local_only', 'pending_upload')
             ORDER BY last_used_at DESC LIMIT 1
            """, arguments: [e.content_hash])
        let twinFile = twin?["file_path"] as String?
        var status = "synced", filePath: String?
        if e.text_content == nil, let object = e.storage_path {
            let rel = localName(e.id, object)
            if let from = twinFile.flatMap(store.mediaURL), let to = store.mediaURL(rel),
               (try? FileManager.default.moveItem(at: from, to: to)) != nil {
                filePath = rel
            } else {
                status = e.byte_size <= autoDownloadMax ? "pending_download" : "remote_only"
            }
        }
        try db.execute(sql: """
            INSERT INTO entries (id, device_id, kind, source, created_at, last_used_at, remote_last_used_at,
                                 content_hash, preview_text, text_content, file_path, remote_path, file_name,
                                 mime_type, byte_size, sync_status, remote_seq)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [e.id, e.device_id, e.kind, e.source, e.created_at, e.last_used_at, e.last_used_at,
                             e.content_hash, e.preview_text, e.text_content, filePath, e.storage_path, e.file_name,
                             e.mime_type, e.byte_size, status, e.server_seq])
        try replaceLinks(db, e.id, e.board_ids, addedAt: e.last_used_at)

        if let twin {
            let twinId: String = twin["id"]
            let before = try linkedBoards(db, e.id)
            try db.execute(sql: """
                INSERT OR IGNORE INTO entry_boards (entry_id, board_id, added_at)
                SELECT ?, board_id, added_at FROM entry_boards WHERE entry_id = ?
                """, arguments: [e.id, twinId])
            // Boards the twin added go up with the entry.
            let dirty = try linkedBoards(db, e.id) != before
            try db.execute(sql: "UPDATE entries SET last_used_at = max(last_used_at, ?), dirty = ? WHERE id = ?",
                           arguments: [twin["last_used_at"] as Int64, dirty, e.id])
            try db.execute(sql: "DELETE FROM entries WHERE id = ?", arguments: [twinId])
            if filePath == nil, let twinFile { files.append(twinFile) }
        }
        return true
    }
}
