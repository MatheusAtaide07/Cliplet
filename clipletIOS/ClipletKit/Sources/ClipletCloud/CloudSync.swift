import ClipletKit
import Foundation
import GRDB

/// One sync cycle between the local database and the space, following the design doc:
/// check the token, pull (devices, boards, entries), then push (boards, entries, deletions,
/// last use) and download what the user asked for.
///
/// Local SQLite is the source of truth. The network is never used inside a transaction, so every
/// step re-checks the row's state when it writes the result: the user may have changed it.
struct CloudSync: Sendable {
    let store: Store
    let api: SupabaseAPI
    let crypto: SpaceCrypto
    /// Called after each visible change, so a list on screen can follow along.
    var onChange: @Sendable () -> Void = {}

    /// Rows committed out of order can have a lower `server_seq` than one already seen, so each
    /// pull looks back this far. Only ids are read again; unchanged rows are not.
    static let overlap: Int64 = 500
    static let headPage = 1000
    static let rowPage = 50
    static let maxInline = 65536
    /// Tombstones are deleted after 90 days: a device away for longer compares all ids instead.
    static let fullCompareAfterMs: Int64 = 80 * 24 * 3600 * 1000
    static let touchAfterMs: Int64 = 3600 * 1000
    static let gcEveryMs: Int64 = 24 * 3600 * 1000

    private var db: any DatabaseWriter { store.writer }

    func run() async throws {
        // Reads with a revoked token just come back empty, so ask explicitly first.
        try await api.rpc("heartbeat")
        try await pull()
        try await mergeDuplicates()
        try await pushBoards()
        try await uploadEntries()
        try await pushEntryBoards()
        try await deleteEntries()
        try await pushLastUsed()
        try await downloadEntries()
        try await collectGarbage()
    }

    // MARK: - Pull

    struct DeviceRow: Decodable { var id, name, platform: String; var revoked_at: Timestamp?; var server_seq: Int64 }
    struct BoardRow: Decodable {
        var id: String; var name_enc: Bytea?; var color: String; var position: Double
        var created_at, updated_at: Timestamp; var deleted_at: Timestamp?; var server_seq: Int64
    }
    /// Just enough of an entry to know whether it has to be read.
    struct EntryHead: Decodable {
        var id: String; var server_seq: Int64; var last_used_at: Timestamp; var deleted_at: Timestamp?
        var purge_copies: Bool
    }
    struct EntryRow: Decodable {
        var id, device_id, kind, source: String
        var created_at, last_used_at: Timestamp
        var byte_size: Int64
        var content_hmac: String?
        var meta_enc, preview_enc, thumbnail_enc: Bytea?
        var deleted_at: Timestamp?
        var server_seq: Int64
        var board_ids: [String]
    }
    struct Meta: Codable { var file_name: String?; var mime_type: String? }

    func pull() async throws {
        let now = nowMs()
        let lastPull = try await db.read { try LocalSpace.state($0, "last_pull_at") }.flatMap { Int64($0) }
        try await pullDevices()
        try await pullBoards()
        try await pullEntries()
        if let lastPull, now - lastPull > Self.fullCompareAfterMs { try await compareAllIds() }
        try await db.write { try LocalSpace.setState($0, "last_pull_at", String(now)) }
    }

    private func cursor(_ table: String) async throws -> Int64 {
        try await db.read { try LocalSpace.state($0, "cursor:\(table)") }.flatMap { Int64($0) } ?? 0
    }

    /// Calls `apply` with each page of rows changed since the cursor, then moves the cursor.
    private func eachPage<T: Decodable>(_ table: String, select: String,
                                        seq: (T) -> Int64, _ apply: ([T]) async throws -> Void) async throws {
        let start = try await cursor(table)
        var last = max(0, start - Self.overlap)
        while true {
            let rows: [T] = try await api.select(table, [
                ("select", select), ("server_seq", "gt.\(last)"), ("order", "server_seq.asc"),
                ("limit", "\(Self.headPage)"),
            ])
            guard let newest = rows.last.map(seq) else { return }
            try await apply(rows)
            last = newest
            if last > start {
                let value = String(last)
                try await db.write { try LocalSpace.setState($0, "cursor:\(table)", value) }
            }
            if rows.count < Self.headPage { return }
        }
    }

    private func pullDevices() async throws {
        try await eachPage("devices", select: "id,name,platform,revoked_at,server_seq", seq: \DeviceRow.server_seq) { rows in
            try await db.write { db in
                for d in rows {
                    try db.execute(sql: """
                        INSERT INTO devices (id, name, platform, revoked_at, remote_seq) VALUES (?, ?, ?, ?, ?)
                        ON CONFLICT(id) DO UPDATE SET name = excluded.name, revoked_at = excluded.revoked_at,
                               remote_seq = excluded.remote_seq
                        """, arguments: [d.id, d.name, d.platform, d.revoked_at?.ms, d.server_seq])
                }
            }
        }
    }

    private func pullBoards() async throws {
        try await eachPage("boards", select: "id,name_enc,color,position,created_at,updated_at,deleted_at,server_seq",
                           seq: \BoardRow.server_seq) { rows in
            let crypto = crypto
            try await db.write { db in for b in rows { try Self.apply(db, board: b, crypto) } }
            onChange()
        }
    }

    static func apply(_ db: Database, board b: BoardRow, _ crypto: SpaceCrypto) throws {
        let local = try Row.fetchOne(db, sql: "SELECT sync_status, dirty, remote_seq FROM boards WHERE id = ?",
                                     arguments: [b.id])
        if let seq = local?["remote_seq"] as Int64?, seq >= b.server_seq { return }
        let status = (local?["sync_status"] as String?).flatMap(SyncStatus.init(rawValue:))

        if b.deleted_at != nil {
            if status == nil { return }
            if status == .localOnly { return try LocalSpace.detach(db, boardId: b.id) } // kept from before joining
            try Boards.unlinkAll(db, boardId: b.id)
            try db.execute(sql: "DELETE FROM boards WHERE id = ?", arguments: [b.id])
            return
        }
        let edited = (local?["dirty"] as Int?) == 1 || status == .pendingUpload
        if status == .pendingRemoteDelete || edited {
            // Something of ours still has to go up, and it wins.
            try db.execute(sql: """
                UPDATE boards SET remote_seq = ?, dirty = CASE sync_status WHEN 'pending_upload' THEN 1 ELSE dirty END,
                       sync_status = CASE sync_status WHEN 'pending_upload' THEN 'synced' ELSE sync_status END
                 WHERE id = ?
                """, arguments: [b.server_seq, b.id])
            return
        }
        let name = b.name_enc.flatMap { try? crypto.open($0.data, SpaceCrypto.context(board: b.id)) }
            .map { String(decoding: $0, as: UTF8.self) } ?? "Unreadable board"
        try db.execute(sql: """
            INSERT INTO boards (id, name, color, position, created_at, updated_at, sync_status, remote_seq)
            VALUES (?, ?, ?, ?, ?, ?, 'synced', ?)
            ON CONFLICT(id) DO UPDATE SET name = excluded.name, color = excluded.color,
                   position = excluded.position, updated_at = excluded.updated_at,
                   sync_status = 'synced', remote_seq = excluded.remote_seq
            """, arguments: [b.id, name, b.color, b.position, b.created_at.ms, b.updated_at.ms, b.server_seq])
        try db.execute(sql: "UPDATE boards SET dirty = 0 WHERE id = ?", arguments: [b.id]) // set by the edit trigger
    }

    private func pullEntries() async throws {
        try await eachPage("entries", select: "id,server_seq,last_used_at,deleted_at,purge_copies",
                           seq: \EntryHead.server_seq) { heads in
            let (needed, files) = try await db.write { db -> ([String], [String]) in
                var needed: [String] = [], files: [String] = []
                for h in heads {
                    if h.deleted_at != nil {
                        if let f = try Self.applyTombstone(db, id: h.id, purge: h.purge_copies) { files.append(f) }
                    } else if try Self.needsRow(db, h) {
                        needed.append(h.id)
                    }
                }
                return (needed, files)
            }
            for f in files { Entries.removeMedia(dataDir: store.dataDir, rel: f) }
            if !files.isEmpty { onChange() }
            for start in stride(from: 0, to: needed.count, by: Self.rowPage) {
                try await fetchRows(Array(needed[start..<min(start + Self.rowPage, needed.count)]))
            }
        }
    }

    private static func needsRow(_ db: Database, _ h: EntryHead) throws -> Bool {
        switch try HiddenEntries.reason(db, id: h.id) {
        case .deleted: return false
        case .expired(let used): // used again on another device: it comes back
            if h.last_used_at.ms <= used { return false }
            try HiddenEntries.unhide(db, id: h.id)
        case nil: break
        }
        let seq = try Int64.fetchOne(db, sql: "SELECT remote_seq FROM entries WHERE id = ?", arguments: [h.id])
        return seq.map { $0 < h.server_seq } ?? true
    }

    /// The entry is no longer in the cloud. A device with the content keeps it as a local entry,
    /// unless the user asked to delete it everywhere. Returns a media file to remove.
    static func applyTombstone(_ db: Database, id: String, purge: Bool) throws -> String? {
        try HiddenEntries.unhide(db, id: id)
        guard let row = try Row.fetchOne(db, sql: "SELECT sync_status, file_path FROM entries WHERE id = ?",
                                         arguments: [id]) else { return nil }
        let status = SyncStatus(rawValue: row["sync_status"])
        if !purge && (status == .synced || status == .pendingUpload || status == .localOnly) {
            try LocalSpace.detach(db, entryId: id)
            return nil
        }
        try db.execute(sql: "DELETE FROM entries WHERE id = ?", arguments: [id])
        return row["file_path"]
    }

    private func fetchRows(_ ids: [String]) async throws {
        let rows: [EntryRow] = try await api.select("entry_catalog", [
            ("select", "*"), ("id", "in.(\(ids.joined(separator: ",")))"),
        ])
        // A device or board created since they were pulled a moment ago.
        let boardIds = Set(rows.flatMap(\.board_ids)), deviceIds = Set(rows.map(\.device_id))
        let (knownBoards, knownDevices) = try await db.read { db in
            (try Set(String.fetchAll(db, sql: "SELECT id FROM boards")),
             try Set(String.fetchAll(db, sql: "SELECT id FROM devices")))
        }
        if !deviceIds.isSubset(of: knownDevices) { try await pullDevices() }
        if !boardIds.isSubset(of: knownBoards) { try await pullBoards() }

        let crypto = crypto
        try await db.write { db in
            for e in rows where e.deleted_at == nil { try Self.apply(db, entry: e, crypto) }
        }
        onChange()
    }

    static func apply(_ db: Database, entry e: EntryRow, _ crypto: SpaceCrypto) throws {
        func open(_ sealed: Bytea?, _ field: String) throws -> Data? {
            try sealed.map { try crypto.open($0.data, SpaceCrypto.context(entry: e.id, field)) }
        }
        let local = try Row.fetchOne(db, sql: "SELECT sync_status, dirty FROM entries WHERE id = ?", arguments: [e.id])
        var dirty = (local?["dirty"] as Int?) == 1
        if let local {
            let status = SyncStatus(rawValue: local["sync_status"])
            if status == .pendingUpload || status == .localOnly {
                // Our own upload whose answer got lost. Its boards may not have made it.
                try db.execute(sql: "UPDATE entries SET sync_status = 'synced', sync_error = NULL WHERE id = ?",
                               arguments: [e.id])
                dirty = true
            }
            try db.execute(sql: """
                UPDATE entries SET remote_seq = ?, remote_last_used_at = ?, last_used_at = max(last_used_at, ?)
                 WHERE id = ?
                """, arguments: [e.server_seq, e.last_used_at.ms, e.last_used_at.ms, e.id])
            if status == .pendingRemoteDelete { return }
        } else {
            var preview: String?, meta = Meta(), thumbnail: Data?, problem: String?
            do {
                preview = try open(e.preview_enc, "preview").map { String(decoding: $0, as: UTF8.self) }
                meta = try open(e.meta_enc, "meta").map { try JSONDecoder().decode(Meta.self, from: $0) } ?? Meta()
                thumbnail = try open(e.thumbnail_enc, "thumbnail")
            } catch {
                problem = CryptoError.cannotDecrypt.localizedDescription
            }
            try db.execute(sql: """
                INSERT INTO entries (id, device_id, kind, source, created_at, last_used_at, remote_last_used_at,
                       content_hash, preview_text, thumbnail, file_name, mime_type, byte_size,
                       sync_status, remote_seq, sync_error)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'remote_only', ?, ?)
                """, arguments: [
                    e.id, e.device_id, e.kind, e.source, e.created_at.ms, e.last_used_at.ms, e.last_used_at.ms,
                    // Until it is downloaded: the plain hash isn't known yet. See mergeDuplicates.
                    e.content_hmac ?? "unknown:\(e.id)", preview, thumbnail, meta.file_name, meta.mime_type,
                    e.byte_size, e.server_seq, problem,
                ])
        }
        if dirty { // this device's board changes haven't been uploaded yet, and they win
            try db.execute(sql: "UPDATE entries SET dirty = 1 WHERE id = ?", arguments: [e.id])
            return
        }
        try db.execute(sql: "DELETE FROM entry_boards WHERE entry_id = ?", arguments: [e.id])
        for board in e.board_ids {
            try db.execute(sql: """
                INSERT OR IGNORE INTO entry_boards (entry_id, board_id, added_at)
                SELECT ?, id, ? FROM boards WHERE id = ? AND sync_status <> 'pending_remote_delete'
                """, arguments: [e.id, e.last_used_at.ms, board])
        }
        try db.execute(sql: "UPDATE entries SET dirty = 0 WHERE id = ?", arguments: [e.id]) // set by the triggers
    }

    /// After a long absence the tombstones of deleted rows may be gone: whatever the cloud no
    /// longer lists was deleted.
    func compareAllIds() async throws {
        struct Id: Decodable { var id: String }
        func all(_ table: String) async throws -> Set<String> {
            var ids = Set<String>(), last = "00000000-0000-0000-0000-000000000000"
            while true {
                let page: [Id] = try await api.select(table, [
                    ("select", "id"), ("deleted_at", "is.null"), ("id", "gt.\(last)"), ("order", "id.asc"),
                    ("limit", "\(Self.headPage)"),
                ])
                ids.formUnion(page.map(\.id))
                guard page.count == Self.headPage, let newest = page.last else { return ids }
                last = newest.id
            }
        }
        let entries = try await all("entries"), boards = try await all("boards")
        let files = try await db.write { db -> [String] in
            var files: [String] = []
            for id in try String.fetchAll(db, sql: """
                SELECT id FROM entries WHERE sync_status IN ('synced', 'remote_only', 'pending_download')
                """) where !entries.contains(id) {
                if let f = try Self.applyTombstone(db, id: id, purge: false) { files.append(f) }
            }
            for id in try String.fetchAll(db, sql: "SELECT id FROM boards WHERE sync_status = 'synced'")
            where !boards.contains(id) {
                try Boards.unlinkAll(db, boardId: id)
                try db.execute(sql: "DELETE FROM boards WHERE id = ?", arguments: [id])
            }
            return files
        }
        for f in files { Entries.removeMedia(dataDir: store.dataDir, rel: f) }
        onChange()
    }

    /// The same content copied here and on another device becomes one entry: the cloud's, with
    /// the content (and boards) this device already has, so there is nothing to upload or download.
    func mergeDuplicates() async throws {
        let crypto = crypto
        let merged = try await db.write { db -> Int in
            let remote = try Row.fetchAll(db, sql: "SELECT id, content_hash FROM entries WHERE sync_status = 'remote_only'")
            if remote.isEmpty { return 0 }
            let byHmac = Dictionary(remote.map { ($0["content_hash"] as String, $0["id"] as String) },
                                    uniquingKeysWith: { a, _ in a })
            var merged = 0
            for row in try Row.fetchAll(db, sql: """
                SELECT id, content_hash FROM entries WHERE sync_status IN ('local_only', 'pending_upload')
                """) {
                guard let target = byHmac[crypto.contentHmac(sha256Hex: row["content_hash"])] else { continue }
                let mine: String = row["id"]
                try db.execute(sql: """
                    UPDATE entries SET (text_content, file_path, file_name, mime_type, content_hash) =
                             (SELECT text_content, file_path, coalesce(entries.file_name, m.file_name),
                                     coalesce(entries.mime_type, m.mime_type), content_hash
                                FROM entries m WHERE m.id = :mine),
                           last_used_at = max(last_used_at, (SELECT last_used_at FROM entries m WHERE m.id = :mine)),
                           sync_status = 'synced', sync_error = NULL
                     WHERE id = :target AND sync_status = 'remote_only'
                    """, arguments: ["mine": mine, "target": target])
                if db.changesCount == 0 { continue }
                try db.execute(sql: """
                    INSERT OR IGNORE INTO entry_boards (entry_id, board_id, added_at)
                    SELECT ?, board_id, added_at FROM entry_boards WHERE entry_id = ?
                    """, arguments: [target, mine])
                try db.execute(sql: "DELETE FROM entries WHERE id = ?", arguments: [mine])
                merged += 1
            }
            return merged
        }
        if merged > 0 { onChange() }
    }

    // MARK: - Push

    private struct LocalBoard: Sendable { var id, name, color: String; var position: Double; var createdAt, updatedAt: Int64 }

    private func boards(where condition: String) async throws -> [LocalBoard] {
        try await db.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM boards WHERE \(condition) ORDER BY position").map {
                LocalBoard(id: $0["id"], name: $0["name"], color: $0["color"], position: $0["position"],
                           createdAt: $0["created_at"], updatedAt: $0["updated_at"])
            }
        }
    }

    func pushBoards() async throws {
        struct New: Encodable { var id: String; var name_enc: Bytea; var color: String; var position: Double; var created_at: Timestamp }
        struct Edit: Encodable { var name_enc: Bytea; var color: String; var position: Double }
        struct Delete: Encodable { var p_id: String }

        // A board edited while its upload was under way (`updated_at` changed) stays dirty.
        for b in try await boards(where: "sync_status = 'pending_upload'") {
            let name = Bytea(try crypto.seal(Data(b.name.utf8), SpaceCrypto.context(board: b.id)))
            let seq = try await api.insert("boards", New(id: b.id, name_enc: name, color: b.color,
                                                         position: b.position, created_at: Timestamp(ms: b.createdAt)))
            try await db.write {
                try $0.execute(sql: """
                    UPDATE boards SET sync_status = 'synced', remote_seq = ?, dirty = updated_at <> ?
                     WHERE id = ? AND sync_status = 'pending_upload'
                    """, arguments: [seq, b.updatedAt, b.id])
            }
        }
        for b in try await boards(where: "sync_status = 'synced' AND dirty = 1") {
            let name = Bytea(try crypto.seal(Data(b.name.utf8), SpaceCrypto.context(board: b.id)))
            try await api.update("boards", id: b.id, Edit(name_enc: name, color: b.color, position: b.position))
            try await db.write {
                try $0.execute(sql: "UPDATE boards SET dirty = 0 WHERE id = ? AND updated_at = ?",
                               arguments: [b.id, b.updatedAt])
            }
        }
        for b in try await boards(where: "sync_status = 'pending_remote_delete'") {
            try await api.rpc("delete_board", Delete(p_id: b.id))
            try await db.write {
                try $0.execute(sql: "DELETE FROM boards WHERE id = ? AND sync_status = 'pending_remote_delete'",
                               arguments: [b.id])
            }
        }
    }

    private struct LocalEntry: Sendable {
        var id, kind, source, contentHash: String
        var createdAt, lastUsedAt, byteSize: Int64
        var preview, text, filePath, fileName, mimeType: String?
    }

    func uploadEntries() async throws {
        let ids = try await db.read {
            try String.fetchAll($0, sql: "SELECT id FROM entries WHERE sync_status = 'pending_upload' ORDER BY seq")
        }
        for id in ids {
            try Task.checkCancellation()
            do {
                try await upload(id)
            } catch let e as CloudError where e == .notAuthorized || e.isTemporary {
                throw e
            } catch let e where !(e is CancellationError) && !(e is DatabaseError) && (e as? URLError)?.code != .cancelled {
                // Trying again wouldn't help: back to local, with the reason, for the user to decide.
                let why = e.localizedDescription
                try await db.write {
                    try $0.execute(sql: """
                        UPDATE entries SET sync_status = 'local_only', sync_error = ?
                         WHERE id = ? AND sync_status = 'pending_upload'
                        """, arguments: [why, id])
                }
            }
            onChange()
        }
    }

    private func upload(_ id: String) async throws {
        struct New: Encodable {
            var id, device_id, kind, source: String
            var created_at, last_used_at: Timestamp
            var byte_size: Int64
            var content_hmac: String
            var meta_enc, preview_enc, thumbnail_enc, payload_enc: Bytea?
            var storage_path: String?
        }
        let found = try await db.read { db -> (LocalEntry, String)? in
            guard let r = try Row.fetchOne(db, sql: "SELECT * FROM entries WHERE id = ? AND sync_status = 'pending_upload'",
                                           arguments: [id]) else { return nil }
            let e = LocalEntry(id: id, kind: r["kind"], source: r["source"], contentHash: r["content_hash"],
                               createdAt: r["created_at"], lastUsedAt: r["last_used_at"], byteSize: r["byte_size"],
                               preview: r["preview_text"], text: r["text_content"], filePath: r["file_path"],
                               fileName: r["file_name"], mimeType: r["mime_type"])
            return (e, try ClipletDatabase.currentDeviceId(db))
        }
        guard let (e, device) = found else { return } // changed meanwhile
        func seal(_ data: Data?, _ field: String) throws -> Bytea? {
            try data.map { Bytea(try crypto.seal($0, SpaceCrypto.context(entry: id, field))) }
        }
        let file = try e.filePath.map { rel -> URL in
            guard let url = store.mediaURL(rel) else { throw ClipletError.invalidMediaPath }
            return url
        }
        var new = New(id: id, device_id: device, kind: e.kind, source: e.source,
                      created_at: Timestamp(ms: e.createdAt), last_used_at: Timestamp(ms: e.lastUsedAt),
                      byte_size: e.byteSize, content_hmac: crypto.contentHmac(sha256Hex: e.contentHash))
        new.preview_enc = try seal(e.preview.map { Data($0.utf8) }, "preview")
        if e.fileName != nil || e.mimeType != nil {
            new.meta_enc = try seal(try JSONEncoder().encode(Meta(file_name: e.fileName, mime_type: e.mimeType)), "meta")
        }
        if let file, e.kind == Kind.image.rawValue { new.thumbnail_enc = try seal(Thumbnail.make(from: file), "thumbnail") }

        if let text = e.text, text.utf8.count <= Self.maxInline {
            new.payload_enc = try seal(Data(text.utf8), "payload")
        } else if let file, e.byteSize <= Self.maxInline {
            new.payload_enc = try seal(try Data(contentsOf: file), "payload")
        } else {
            // Large: the file goes up before the row, so the row never points at nothing.
            let temporary = FileManager.default.temporaryDirectory
            let sealed = temporary.appendingPathComponent("up-\(UUIDv7.generate())")
            defer { try? FileManager.default.removeItem(at: sealed) }
            if let file {
                try crypto.sealFile(file, to: sealed, SpaceCrypto.context(entry: id, "file"))
            } else {
                let plain = temporary.appendingPathComponent("up-\(UUIDv7.generate())")
                defer { try? FileManager.default.removeItem(at: plain) }
                try Data((e.text ?? "").utf8).write(to: plain)
                try crypto.sealFile(plain, to: sealed, SpaceCrypto.context(entry: id, "file"))
            }
            try await api.upload(sealed, entryId: id)
            new.storage_path = "media/\(id)"
        }
        let seq = try await api.insert("entries", new)
        try await db.write { db in
            // Its boards go up right after, with the other board changes.
            try db.execute(sql: """
                UPDATE entries SET sync_status = 'synced', sync_error = NULL, remote_seq = ?, remote_last_used_at = ?,
                       dirty = EXISTS (SELECT 1 FROM entry_boards WHERE entry_id = entries.id)
                 WHERE id = ? AND sync_status = 'pending_upload'
                """, arguments: [seq, e.lastUsedAt, id])
        }
    }

    func pushEntryBoards() async throws {
        struct Set: Encodable { var p_entry_id: String; var p_board_ids: [String] }
        @Sendable func members(_ db: Database, _ id: String) throws -> [String] {
            try String.fetchAll(db, sql: "SELECT board_id FROM entry_boards WHERE entry_id = ? ORDER BY board_id",
                                arguments: [id])
        }
        let changed = try await db.read { db -> [(String, [String])] in
            try String.fetchAll(db, sql: """
                SELECT id FROM entries e WHERE dirty = 1 AND sync_status IN ('synced', 'remote_only', 'pending_download')
                   -- A board created since pushBoards ran: next time.
                   AND NOT EXISTS (SELECT 1 FROM entry_boards eb JOIN boards b ON b.id = eb.board_id
                                    WHERE eb.entry_id = e.id AND b.sync_status <> 'synced')
                """).map { ($0, try members(db, $0)) }
        }
        for (id, boards) in changed {
            var seq: Int64?
            do {
                seq = try await api.rpc("set_entry_boards", Set(p_entry_id: id, p_board_ids: boards), returning: Int64.self)
            } catch CloudError.refused(_, "P0001", _) {
                // The entry or a board was deleted on another device a moment ago. Take the
                // cloud's version on the next pull.
            }
            let newSeq = seq
            try await db.write { db in
                guard try members(db, id) == boards else { return } // changed again: still dirty
                try db.execute(sql: "UPDATE entries SET dirty = 0, remote_seq = ? WHERE id = ?", arguments: [newSeq, id])
            }
        }
    }

    private struct Ids: Encodable { var p_ids: [String] }

    func deleteEntries() async throws {
        let ids = try await db.read {
            try String.fetchAll($0, sql: "SELECT id FROM entries WHERE sync_status = 'pending_remote_delete'")
        }
        if ids.isEmpty { return }
        try await api.rpc("delete_entries_everywhere", Ids(p_ids: ids))
        try await db.write { db in
            for id in ids { try db.execute(sql: "DELETE FROM entries WHERE id = ?", arguments: [id]) }
            try db.execute(sql: "DELETE FROM sync_state WHERE key = 'last_gc_at'") // clean up now
        }
    }

    /// Tells the cloud when an entry was last used, for its own retention and the other devices'
    /// order. At most once an hour per entry: every update makes the other devices read the row.
    func pushLastUsed() async throws {
        struct Touch: Encodable { var p_ids: [String]; var p_used_at: [Timestamp] }
        let used = try await db.read { db -> [(String, Int64)] in
            try Row.fetchAll(db, sql: """
                SELECT id, last_used_at FROM entries
                 WHERE sync_status IN ('synced', 'remote_only', 'pending_download')
                   AND last_used_at - remote_last_used_at > ?
                """, arguments: [Self.touchAfterMs]).map { ($0["id"], $0["last_used_at"]) }
        }
        if used.isEmpty { return }
        try await api.rpc("touch_entries", Touch(p_ids: used.map(\.0), p_used_at: used.map { Timestamp(ms: $0.1) }))
        try await db.write { db in
            for (id, ms) in used {
                try db.execute(sql: "UPDATE entries SET remote_last_used_at = ? WHERE id = ?", arguments: [ms, id])
            }
        }
    }

    // MARK: - Download

    func downloadEntries() async throws {
        let ids = try await db.read {
            try String.fetchAll($0, sql: "SELECT id FROM entries WHERE sync_status = 'pending_download' ORDER BY last_used_at DESC")
        }
        for id in ids {
            try Task.checkCancellation()
            do {
                try await download(id)
            } catch let e as CloudError where e == .notAuthorized || e.isTemporary {
                throw e
            } catch let e where !(e is CancellationError) && !(e is DatabaseError) && (e as? URLError)?.code != .cancelled {
                let why = e.localizedDescription
                try await db.write {
                    try $0.execute(sql: """
                        UPDATE entries SET sync_status = 'remote_only', sync_error = ?
                         WHERE id = ? AND sync_status = 'pending_download'
                        """, arguments: [why, id])
                }
            }
            onChange()
        }
    }

    private func download(_ id: String) async throws {
        struct Payload: Decodable { var payload_enc: Bytea?; var storage_path: String? }
        let rows: [Payload] = try await api.select("entries", [
            ("select", "payload_enc,storage_path"), ("id", "eq.\(id)"), ("deleted_at", "is.null"),
        ])
        guard let row = rows.first else {
            throw CloudError.refused(status: 404, code: nil, message: "it is no longer in the cloud")
        }
        let found = try await db.read { db -> (Kind, String?, String?)? in
            try Row.fetchOne(db, sql: "SELECT kind, mime_type, file_name FROM entries WHERE id = ?", arguments: [id])
                .map { (Kind(rawValue: $0["kind"]) ?? .unknown, $0["mime_type"], $0["file_name"]) }
        }
        guard let (kind, mime, name) = found else { return }
        let isText = [.text, .link, .color].contains(kind)
        var ext = isText ? "txt" : Classify.extForMime(mime ?? "")
        if ext == "bin" { ext = Classify.storedExt(((name ?? "") as NSString).pathExtension) }

        var text: String?, staged: Staged?
        if let sealed = row.payload_enc {
            let plain = try crypto.open(sealed.data, SpaceCrypto.context(entry: id, "payload"))
            if isText, plain.count <= store.inlineMax, let s = String(data: plain, encoding: .utf8) {
                text = s
            } else {
                staged = try store.stage(data: plain, ext: ext)
            }
        } else {
            let sealed = try await api.download(entryId: id)
            defer { try? FileManager.default.removeItem(at: sealed) }
            let plain = FileManager.default.temporaryDirectory.appendingPathComponent("down-\(UUIDv7.generate())")
            defer { try? FileManager.default.removeItem(at: plain) }
            try crypto.openFile(sealed, to: plain, SpaceCrypto.context(entry: id, "file"))
            staged = try store.stage(contentsOf: plain, ext: ext)
        }
        let hash = staged?.hash ?? ContentHasher.hash(text: text ?? "")
        let path = try staged.map { try store.persist($0, entryId: id) }
        let inline = text
        do {
            let saved = try await db.write { db -> Bool in
                try db.execute(sql: """
                    UPDATE entries SET text_content = ?, file_path = ?, content_hash = ?, sync_status = 'synced',
                           sync_error = NULL
                     WHERE id = ? AND sync_status = 'pending_download'
                    """, arguments: [inline, path, hash, id])
                return db.changesCount > 0
            }
            if !saved, let path { Entries.removeMedia(dataDir: store.dataDir, rel: path) } // deleted meanwhile
        } catch {
            if let path { Entries.removeMedia(dataDir: store.dataDir, rel: path) }
            throw error
        }
    }

    /// Lets the Edge Function delete the files of entries removed from the cloud: right after a
    /// deletion, and otherwise once a day.
    func collectGarbage() async throws {
        let now = nowMs()
        let last = try await db.read { try LocalSpace.state($0, "last_gc_at") }.flatMap { Int64($0) } ?? 0
        if now - last < Self.gcEveryMs { return }
        do {
            try await api.collectGarbage()
        } catch is CloudError {
            return // only a cleanup: it runs again next time
        }
        try await db.write { try LocalSpace.setState($0, "last_gc_at", String(now)) }
    }
}
