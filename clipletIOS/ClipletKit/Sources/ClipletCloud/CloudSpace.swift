import ClipletKit
import Foundation
import GRDB

/// This device's connection to the user's space: joining and leaving it, the other devices, and
/// syncing. One per app.
public actor CloudSpace {
    public struct Status: Equatable, Sendable {
        /// Nil when not connected.
        public var project: ProjectConfig?
        /// A recovery code the user hasn't confirmed saving yet.
        public var unsavedRecoveryCode: String?
        public var lastSync: Date?
        /// Entries on their way up.
        public var pendingUploads = 0

        public init() {}
        public var isConnected: Bool { project != nil }
    }

    private let store: Store
    private let credentials: any CredentialStore
    private let session: URLSession
    private let device: DeviceInfo
    private let onChange: @Sendable () -> Void

    private var running: Task<Void, Error>?
    private var runAgain = false

    /// `onChange` is called (on any thread) when a sync changes something visible.
    public init(store: Store, credentials: any CredentialStore = KeychainCredentialStore(), device: DeviceInfo,
                session: URLSession? = nil, onChange: @escaping @Sendable () -> Void = {}) {
        self.store = store
        self.credentials = credentials
        self.device = device
        self.session = session ?? SupabaseAPI.makeSession()
        self.onChange = onChange
    }

    private func api(_ project: ProjectConfig, token: String?) -> SupabaseAPI {
        SupabaseAPI(project: project, token: token, session: session)
    }

    private func enrolled() throws -> SpaceCredentials {
        guard let c = try credentials.load(), c.enrolled else { throw CloudError.notConnected }
        return c
    }

    // MARK: - Status

    /// Call once at start: brings the database and the Keychain back in line when only one of
    /// them survived (the app was reinstalled, or restored from a backup on another device).
    public func start() async throws {
        let saved = try credentials.load()
        guard let saved, saved.enrolled else {
            if saved == nil, try await store.writer.read({ try LocalSpace.state($0, LocalSpace.spaceKey) }) != nil {
                try await store.writer.write { try LocalSpace.leave($0) }
                onChange()
            }
            return
        }
        try await adopt(saved)
    }

    public func status() async throws -> Status {
        var out = Status()
        guard let c = try credentials.load(), c.enrolled else { return out }
        out.project = c.project
        out.unsavedRecoveryCode = c.unsavedRecoveryCode
        let (last, pending) = try await store.writer.read { db in
            (try LocalSpace.state(db, "last_pull_at"),
             try Int.fetchOne(db, sql: "SELECT count(*) FROM entries WHERE sync_status = 'pending_upload'") ?? 0)
        }
        out.lastSync = last.flatMap { Double($0) }.map { Date(timeIntervalSince1970: $0 / 1000) }
        out.pendingUploads = pending
        return out
    }

    // MARK: - Joining

    private struct Bootstrap: Encodable {
        var p_device_id, p_name, p_platform: String
        var p_token_hash, p_wrapped_key, p_kdf_salt: Bytea
        var p_kdf_params: RecoveryCode.KDF
        var p_recovery_hash: Bytea
    }
    private struct Claim: Encodable {
        var p_code: String?
        var p_recovery_proof: Bytea?
        var p_device_id, p_name, p_platform: String
        var p_token_hash: Bytea
    }

    /// Sets up a new space in a Supabase project with no devices yet. The recovery code it
    /// creates is in `status().unsavedRecoveryCode` until `confirmRecoveryCodeSaved()`.
    public func createSpace(_ project: ProjectConfig) async throws {
        if try await finishInterruptedJoin() { return }
        let key = Sodium.random(SpaceCrypto.keyBytes), code = RecoveryCode.generate()
        let wrapped = try code.wrap(spaceKey: key)
        var c = try await newCredentials(project, spaceKey: key)
        c.unsavedRecoveryCode = code.formatted
        try await join(c) { api, c in
            try await api.rpc("bootstrap_space", Bootstrap(
                p_device_id: c.deviceId, p_name: device.name, p_platform: device.platform,
                p_token_hash: Bytea(sha256(c.token)), p_wrapped_key: Bytea(wrapped.key),
                p_kdf_salt: Bytea(wrapped.salt), p_kdf_params: wrapped.kdf,
                p_recovery_hash: Bytea(sha256(code.proof))))
        }
    }

    /// Joins with the QR code shown on a paired device.
    public func join(_ pairing: PairingPayload) async throws {
        if try await finishInterruptedJoin() { return }
        let c = try await newCredentials(pairing.project, spaceKey: pairing.spaceKey)
        try await join(c) { api, c in
            try await api.rpc("claim_pairing", Claim(
                p_code: pairing.code, p_device_id: c.deviceId, p_name: device.name,
                p_platform: device.platform, p_token_hash: Bytea(sha256(c.token))))
        }
    }

    /// Joins with the recovery code, when no paired device is at hand.
    public func recover(_ project: ProjectConfig, code: RecoveryCode) async throws {
        struct Vault: Decodable { var wrapped_key, kdf_salt: Bytea; var kdf_params: RecoveryCode.KDF }
        if try await finishInterruptedJoin() { return }
        var c = try await newCredentials(project, spaceKey: Data())
        // The key comes in the answer, so there is nothing to save beforehand. If the answer is
        // lost, the next try enrolls again and the unused device can be removed from the list.
        let vault = try await api(project, token: nil).rpc("claim_with_recovery", Claim(
            p_recovery_proof: Bytea(code.proof), p_device_id: c.deviceId, p_name: device.name,
            p_platform: device.platform, p_token_hash: Bytea(sha256(c.token))), returning: [Vault].self)
        guard let v = vault.first else { throw CloudError.badResponse }
        c.spaceKey = try code.unwrap(.init(key: v.wrapped_key.data, salt: v.kdf_salt.data, kdf: v.kdf_params))
        c.enrolled = true
        try credentials.save(c)
        try await adopt(c)
    }

    private func newCredentials(_ project: ProjectConfig, spaceKey: Data) async throws -> SpaceCredentials {
        guard Sodium.isReady else { throw CryptoError.unavailable }
        return SpaceCredentials(project: project, deviceId: UUIDv7.generate(), token: SpaceCredentials.newToken(),
                                spaceKey: spaceKey, enrolled: false, unsavedRecoveryCode: nil)
    }

    /// Saves the credentials before asking the server to enroll this device. If the answer gets
    /// lost, the device may be enrolled with a token (and, for a new space, a key) that would
    /// otherwise be gone for good.
    private func join(_ pending: SpaceCredentials,
                      _ enroll: (SupabaseAPI, SpaceCredentials) async throws -> Void) async throws {
        try credentials.save(pending)
        do {
            try await enroll(api(pending.project, token: nil), pending)
        } catch let e as CloudError where !e.isTemporary {
            try credentials.delete()
            throw e
        }
        var c = pending
        c.enrolled = true
        try credentials.save(c)
        try await adopt(c)
    }

    /// After a join whose answer never arrived: asks the server whether it went through.
    private func finishInterruptedJoin() async throws -> Bool {
        guard var c = try credentials.load() else { return false }
        if c.enrolled { return true }
        do {
            try await api(c.project, token: c.token).rpc("heartbeat")
        } catch let e as CloudError where !e.isTemporary {
            try credentials.delete()
            return false
        }
        c.enrolled = true
        try credentials.save(c)
        try await adopt(c)
        return true
    }

    /// Makes the local database belong to the space.
    private func adopt(_ c: SpaceCredentials) async throws {
        let id = c.deviceId, space = c.project.url.absoluteString
        try await store.writer.write { db in
            try LocalSpace.changeDeviceId(db, to: id)
            try LocalSpace.setState(db, LocalSpace.spaceKey, space)
        }
    }

    public func confirmRecoveryCodeSaved() throws {
        guard var c = try credentials.load() else { return }
        c.unsavedRecoveryCode = nil
        try credentials.save(c)
    }

    // MARK: - Managing the space

    /// A new single-use pairing code, valid for 10 minutes, as the text of a QR code.
    public func pairingCode() async throws -> (text: String, expires: Date) {
        struct Code: Encodable { var p_code: String }
        let c = try enrolled(), code = Sodium.random(32).base64URL
        let expires = try await api(c.project, token: c.token)
            .rpc("create_pairing_code", Code(p_code: code), returning: Timestamp.self)
        return (PairingPayload(project: c.project, code: code, spaceKey: c.spaceKey).text,
                Date(timeIntervalSince1970: Double(expires.ms) / 1000))
    }

    /// Replaces the recovery code; the old one stops working.
    public func newRecoveryCode() async throws {
        struct Rotate: Encodable {
            var p_wrapped_key, p_kdf_salt: Bytea; var p_kdf_params: RecoveryCode.KDF; var p_recovery_hash: Bytea
        }
        var c = try enrolled()
        let code = RecoveryCode.generate(), wrapped = try code.wrap(spaceKey: c.spaceKey)
        try await api(c.project, token: c.token).rpc("rotate_recovery", Rotate(
            p_wrapped_key: Bytea(wrapped.key), p_kdf_salt: Bytea(wrapped.salt), p_kdf_params: wrapped.kdf,
            p_recovery_hash: Bytea(sha256(code.proof))))
        c.unsavedRecoveryCode = code.formatted
        try credentials.save(c)
    }

    /// Removes another device from the space. Its token stops working right away; what it has
    /// already downloaded stays on it.
    public func remove(deviceId: String) async throws {
        struct Revoke: Encodable { var p_id: String }
        let c = try enrolled()
        try await api(c.project, token: c.token).rpc("revoke_device", Revoke(p_id: deviceId))
        try await store.writer.write {
            try $0.execute(sql: "UPDATE devices SET revoked_at = ? WHERE id = ?", arguments: [nowMs(), deviceId])
        }
    }

    /// Leaves the space. Entries with their content here stay as local entries; the cloud copy
    /// isn't touched. Returns false if the server couldn't be told, in which case this device
    /// stays in the other devices' list until someone removes it there.
    @discardableResult
    public func disconnect() async throws -> Bool {
        struct Revoke: Encodable { var p_id: String }
        running?.cancel()
        _ = try? await running?.value
        guard let c = try credentials.load() else { return true }
        var told = true
        do {
            try await api(c.project, token: c.token).rpc("revoke_device", Revoke(p_id: c.deviceId))
        } catch {
            told = (error as? CloudError) == .notAuthorized // already removed
        }
        // The database first: if this stops halfway, start() reconnects instead of losing track.
        try await store.writer.write { try LocalSpace.leave($0) }
        try credentials.delete()
        onChange()
        return told
    }

    // MARK: - Sync

    /// Runs a sync cycle. Called while one is running, it waits for that one and then for one
    /// more, so changes made in the meantime are included.
    public func sync() async throws {
        if let running {
            runAgain = true
            return try await running.value
        }
        let task = Task { try await self.cycles() }
        running = task
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func cycles() async throws {
        defer { running = nil }
        repeat {
            runAgain = false
            let c = try enrolled()
            try await CloudSync(store: store, api: api(c.project, token: c.token),
                                crypto: SpaceCrypto(spaceKey: c.spaceKey), onChange: onChange).run()
        } while runAgain && !Task.isCancelled
    }

    /// Stops the running cycle. Everything it was doing is picked up by the next one.
    public func cancelSync() { running?.cancel() }

    /// Yields when another device changed something, and after every (re)connection.
    public func remoteChanges() throws -> AsyncStream<Void> {
        let c = try enrolled()
        return Realtime.changes(project: c.project, session: session)
    }
}
