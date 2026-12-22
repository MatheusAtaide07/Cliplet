import Foundation
import GRDB

/// Content written to `media/.tmp-<uuid>` and hashed on the way. The temporary file is removed
/// when this object goes away, unless it was moved to its final name.
public final class Staged {
    private var tmp: URL?
    public let hash: String
    public let size: Int64
    /// Extension for the final file name, without the dot.
    public let ext: String

    init(tmp: URL, hash: String, size: Int64, ext: String) {
        self.tmp = tmp
        self.hash = hash
        self.size = size
        self.ext = ext
    }

    func persist(to url: URL) throws {
        guard let tmp else { preconditionFailure("staged file already persisted") }
        do {
            try FileManager.default.moveItem(at: tmp, to: url)
            self.tmp = nil
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            self.tmp = nil
            throw error
        }
    }

    deinit {
        if let tmp { try? FileManager.default.removeItem(at: tmp) }
    }
}

public enum Content {
    /// Text, link or color up to `inline_max_bytes`: goes in `entries.text_content`.
    case inline(String)
    /// Everything else: goes to `media/<id>.<ext>`.
    case file(Staged)
}

public struct Item {
    public var kind: Kind
    public var mimeType: String?
    public var fileName: String?
    public var previewText: String?
    public var content: Content

    public init(kind: Kind, mimeType: String?, fileName: String?, previewText: String?, content: Content) {
        self.kind = kind
        self.mimeType = mimeType
        self.fileName = fileName
        self.previewText = previewText
        self.content = content
    }
}

public enum Outcome: Equatable {
    case new(id: String, kind: Kind, filePath: String?, size: Int64)
    case duplicate(id: String, kind: String, touched: Bool)
}

/// Writes captured items to SQLite and the media folder, without duplicates.
/// A port of clipletLinux/crates/daemon/src/store.rs.
public final class Store: Sendable {
    public let writer: any DatabaseWriter
    public let dataDir: URL
    let mediaDir: URL
    /// This device's id. Read from the database each time: it changes when the device leaves a
    /// cloud space.
    public var deviceId: String {
        get throws { try writer.read(ClipletDatabase.currentDeviceId) }
    }
    /// Above this many bytes, text goes to a file (`settings.inline_max_bytes`).
    public let inlineMax: Int

    static let tmpPrefix = ".tmp-"
    static let chunkSize = 64 * 1024

    public init(writer: any DatabaseWriter, dataDir: URL, device: DeviceInfo) throws {
        self.writer = writer
        self.dataDir = dataDir
        let media = dataDir.appendingPathComponent(Paths.mediaDir, isDirectory: true)
        mediaDir = media
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        Self.removeLeftoverTmp(in: media)
        let inlineMax = try writer.write { db -> Int64 in
            _ = try ClipletDatabase.currentDevice(db, device)
            return try ClipletDatabase.settingInt(db, "inline_max_bytes", default: 65536)
        }
        self.inlineMax = Int(Swift.max(0, inlineMax))
    }

    /// Opens the shared database in the App Group container.
    public static func openShared(device: DeviceInfo, observesSuspension: Bool = false) throws -> Store {
        let dir = try Paths.dataDir()
        let pool = try ClipletDatabase.open(at: Paths.dbURL(in: dir), observesSuspension: observesSuspension)
        return try Store(writer: pool, dataDir: dir, device: device)
    }

    // MARK: - Staging

    private func newTmp() -> URL {
        mediaDir.appendingPathComponent(Self.tmpPrefix + UUIDv7.generate(), isDirectory: false)
    }

    /// Streams a file into a temporary file in the media folder, hashing it.
    public func stage(contentsOf source: URL, ext: String) throws -> Staged {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        return try stage(ext: ext) { try input.read(upToCount: Self.chunkSize) }
    }

    /// Writes in-memory bytes to a temporary file in the media folder, hashing them.
    public func stage(data: Data, ext: String) throws -> Staged {
        var offset = data.startIndex
        return try stage(ext: ext) {
            guard offset < data.endIndex else { return nil }
            let end = min(offset + Self.chunkSize, data.endIndex)
            defer { offset = end }
            return data.subdata(in: offset..<end)
        }
    }

    /// `next` returns the next chunk, or nil (or empty data) at the end.
    private func stage(ext: String, next: () throws -> Data?) throws -> Staged {
        let tmp = newTmp()
        guard FileManager.default.createFile(atPath: tmp.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: tmp.path])
        }
        var hasher = ContentHasher()
        var size: Int64 = 0
        do {
            let out = try FileHandle(forWritingTo: tmp)
            defer { try? out.close() }
            while let chunk = try next(), !chunk.isEmpty {
                hasher.update(chunk)
                try out.write(contentsOf: chunk)
                size += Int64(chunk.count)
            }
            try out.synchronize()
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        return Staged(tmp: tmp, hash: hasher.finish(), size: size, ext: Classify.storedExt(ext))
    }

    /// Copied text as an item: classified as text, color or link, and inline unless it is
    /// bigger than `inline_max_bytes`. Nil for empty or whitespace-only text (as on Linux).
    public func textItem(_ text: String) throws -> Item? {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        let cls = Classify.classifyText(text)
        let content: Content = text.utf8.count > inlineMax
            ? .file(try stage(data: Data(text.utf8), ext: "txt"))
            : .inline(text)
        return Item(kind: cls.kind, mimeType: "text/plain", fileName: nil,
                    previewText: cls.preview, content: content)
    }

    /// Moves staged content to its place in `media/` for an entry and returns the relative path.
    public func persist(_ staged: Staged, entryId: String) throws -> String {
        let rel = "\(Paths.mediaDir)/\(entryId).\(staged.ext)"
        guard let url = mediaURL(rel) else { throw ClipletError.invalidMediaPath }
        try? FileManager.default.removeItem(at: url) // left by a download that failed halfway
        try staged.persist(to: url)
        return rel
    }

    // MARK: - Saving

    /// Saves an item unless the same content is already in the history. A duplicate only gets
    /// its `last_used_at` moved to now (when `touchDuplicates` is set), so it rises to the top
    /// of the history instead of appearing twice.
    public func ingest(_ item: Item, source: ClipletDatabase.Source,
                       touchDuplicates: Bool = true) throws -> Outcome {
        let now = nowMs()
        let id = UUIDv7.generate()
        let hash: String
        // Where a file item will be moved, decided up front so a failed insert can remove it.
        let rel: String?
        switch item.content {
        case .inline(let text):
            hash = ContentHasher.hash(text: text)
            rel = nil
        case .file(let staged):
            hash = staged.hash
            rel = "\(Paths.mediaDir)/\(id).\(staged.ext)"
        }
        let dest = rel.map { dataDir.appendingPathComponent($0, isDirectory: false) }

        do {
            return try writer.writeWithoutTransaction { db -> Outcome in
                var outcome: Outcome?
                // IMMEDIATE takes the write lock up front, so the check and the insert can't
                // interleave with the other process (app or extension).
                try db.inTransaction(.immediate) {
                    if let existing = try ClipletDatabase.findByHash(db, hash) {
                        if touchDuplicates {
                            try ClipletDatabase.touch(db, id: existing.id, nowMs: now)
                        }
                        // A staged file is deleted when `item` goes away.
                        outcome = .duplicate(id: existing.id, kind: existing.kind, touched: touchDuplicates)
                        return .commit
                    }

                    let textContent: String?
                    let size: Int64
                    switch item.content {
                    case .inline(let text):
                        textContent = text
                        size = Int64(text.utf8.count)
                    case .file(let staged):
                        try staged.persist(to: dest!)
                        textContent = nil
                        size = staged.size
                    }

                    try ClipletDatabase.insertEntry(db, .init(
                        id: id, deviceId: try ClipletDatabase.currentDeviceId(db), kind: item.kind, source: source,
                        contentHash: hash, previewText: item.previewText,
                        textContent: textContent, filePath: rel, fileName: item.fileName,
                        mimeType: item.mimeType, byteSize: size), nowMs: now)
                    // Off by default: nothing goes to the cloud unless the user asks for it.
                    if try ClipletDatabase.settingInt(db, "auto_upload", default: 0) != 0 {
                        try Entries.queueUpload(db, id: id)
                    }
                    outcome = .new(id: id, kind: item.kind, filePath: rel, size: size)
                    return .commit
                }
                return outcome!
            }
        } catch {
            // The insert or the commit failed: don't leave a file no row points at. (For a
            // duplicate nothing was moved to `dest`, so there is nothing to remove.)
            if let dest { try? FileManager.default.removeItem(at: dest) }
            throw error
        }
    }

    /// Temporary files left behind if a capture was killed mid-write. Unlike on Linux (one
    /// daemon), the app and the extension can run at the same time, so only files untouched
    /// for an hour are removed: a fresh one may be the other process's capture in progress.
    static func removeLeftoverTmp(in mediaDir: URL, olderThan age: TimeInterval = 3600) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: mediaDir.path) else { return }
        let cutoff = Date().addingTimeInterval(-age)
        for name in names where name.hasPrefix(tmpPrefix) {
            let url = mediaDir.appendingPathComponent(name)
            let modified = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
            if let modified, modified > cutoff { continue }
            try? fm.removeItem(at: url)
        }
    }
}
