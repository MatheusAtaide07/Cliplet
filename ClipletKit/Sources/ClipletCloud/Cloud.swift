import ClipletKit
import Foundation
import GRDB

/// This device's connection to the user's Supabase project. One per app.
public actor Cloud {
    public struct Status: Equatable, Sendable {
        /// Nil when not connected.
        public var projectURL: String?
        public var lastSync: Date?
        public var pendingUploads = 0, pendingDownloads = 0, failed = 0

        public init() {}
        public var isConnected: Bool { projectURL != nil }
    }

    private let store: Store
    private let keys: any KeyStore
    private let session = SupabaseAPI.makeSession()
    private let onChange: @Sendable () -> Void

    private var engine: (config: CloudConfig, engine: SyncEngine)?
    /// Read from the Keychain once: a Mac may ask for permission each time.
    private var key: String?
    private var running: Task<SyncReport, Error>?
    /// Something changed during the running pass: run another. The value is its `retryFailed`.
    private var again: Bool?

    /// `onChange` is called (on any thread) when a sync changes something visible.
    public init(store: Store, keys: any KeyStore = KeychainKeyStore(), onChange: @escaping @Sendable () -> Void = {}) {
        self.store = store
        self.keys = keys
        self.onChange = onChange
    }

    private func config() async throws -> CloudConfig? {
        let url = try await store.writer.read { try ClipletDatabase.settingText($0, CloudConfig.urlSetting) } ?? ""
        guard !url.isEmpty else { return nil }
        if key == nil { key = try keys.load() }
        guard let key else { return nil }
        return try CloudConfig(url: url, key: key)
    }

    /// The text of a QR code that connects another device to the same project. It holds the secret key.
    public func connectionCode() async throws -> String {
        guard let config = try await config() else { throw CloudError.notConnected }
        return try config.connectionCode()
    }

    public func status() async throws -> Status {
        var out = Status()
        guard let config = try await config() else { return out }
        out.projectURL = config.url
        out = try await store.writer.read { [out] db in
            var out = out
            out.lastSync = try SyncEngine.state(db, "last_pull_at").flatMap { Double($0) }
                .map { Date(timeIntervalSince1970: $0 / 1000) }
            let counts = try Row.fetchOne(db, sql: """
                SELECT count(*) FILTER (WHERE sync_status = 'pending_upload' AND sync_error IS NULL) AS up,
                       count(*) FILTER (WHERE sync_status = 'pending_download' AND sync_error IS NULL) AS down,
                       count(*) FILTER (WHERE sync_error IS NOT NULL) AS failed
                  FROM entries
                """)
            out.pendingUploads = counts?["up"] ?? 0
            out.pendingDownloads = counts?["down"] ?? 0
            out.failed = counts?["failed"] ?? 0
            return out
        }
        return out
    }

    /// Checks that the key works and the project is set up, then saves both.
    public func connect(_ config: CloudConfig) async throws {
        try await SupabaseAPI(config: config, session: session).checkSetup()
        await stop()
        try keys.save(config.key)
        key = config.key
        try await store.writer.write { try ClipletDatabase.setSetting($0, CloudConfig.urlSetting, config.url) }
    }

    /// Forgets the project and its key. Nothing is deleted, here or in the cloud, and connecting
    /// to the same project again continues where it stopped.
    public func disconnect() async throws {
        await stop()
        try keys.delete()
        key = nil
        try await store.writer.write { db in
            try ClipletDatabase.setSetting(db, CloudConfig.urlSetting, "")
            try ClipletDatabase.setSetting(db, "auto_upload", "0")
        }
        onChange()
    }

    private func stop() async {
        again = nil
        running?.cancel()
        _ = try? await running?.value
        engine = nil
    }

    /// Runs a pass. Called while one is running, it waits for that one and then for one more, so
    /// changes made in the meantime are included. `retryFailed`: also items that failed before.
    @discardableResult
    public func sync(retryFailed: Bool = false) async throws -> SyncReport {
        if let running {
            again = (again ?? false) || retryFailed
            return try await running.value
        }
        let task = Task { try await self.passes(retryFailed: retryFailed) }
        running = task
        return try await task.value
    }

    private func passes(retryFailed: Bool) async throws -> SyncReport {
        defer { (running, again) = (nil, nil) }
        var retryFailed = retryFailed
        while true {
            guard let config = try await config() else { throw CloudError.notConnected }
            if engine?.config != config {
                engine = (config, SyncEngine(store: store, api: SupabaseAPI(config: config, session: session),
                                             onChange: onChange))
            }
            let report = try await engine!.engine.sync(retryFailed: retryFailed)
            try Task.checkCancellation()
            guard let next = again else { return report }
            (retryFailed, again) = (next, nil)
        }
    }
}
