import Foundation

/// Why a call to the cloud failed, sorted by what the sync does about it.
/// The same categories as `RemoteError` in clipletLinux/crates/sync/src/remote.rs.
public enum CloudError: LocalizedError, Equatable {
    /// Couldn't reach the server, or it failed (5xx, 429): try again later.
    case unreachable(String)
    /// The key was refused. Nothing works until the user fixes it.
    case auth(String)
    /// The tables or the bucket are missing: the user has to run setup.sql.
    case setup(String)
    /// This one request was refused (bad data, file too large…). Only its item failed.
    case rejected(String)
    case notConnected

    public var errorDescription: String? {
        switch self {
        case .unreachable(let m), .auth(let m), .setup(let m), .rejected(let m): m
        case .notConnected: "This device isn't connected to a Supabase project."
        }
    }
}

// MARK: - Rows. Null is sent as null, like the Linux app does; the server fills in `server_seq`.

struct RemoteDevice: Codable, Equatable, Sendable {
    var id, name, platform: String
    var revoked_at: Int64?
    var server_seq: Int64 = 0

    func encode(to encoder: Encoder) throws { // only what this device may set
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(platform, forKey: .platform)
    }
}

struct RemoteBoard: Codable, Equatable, Sendable {
    var id, name, color: String
    var position: Double
    var created_at, updated_at: Int64
    var deleted_at: Int64?
    var server_seq: Int64 = 0

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(color, forKey: .color)
        try c.encode(position, forKey: .position)
        try c.encode(created_at, forKey: .created_at)
        try c.encode(updated_at, forKey: .updated_at)
        try c.encode(deleted_at, forKey: .deleted_at)
    }
}

/// Exactly one of `text_content` / `storage_path` is set, except on deleted rows.
struct RemoteEntry: Codable, Equatable, Sendable {
    var id, device_id, kind, source: String
    var created_at, last_used_at: Int64
    var content_hash: String
    var preview_text, text_content: String?
    /// Object name in the bucket.
    var storage_path: String?
    var file_name, mime_type: String?
    var byte_size: Int64
    var board_ids: [String]
    var deleted_at: Int64?
    var server_seq: Int64 = 0

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(device_id, forKey: .device_id)
        try c.encode(kind, forKey: .kind)
        try c.encode(source, forKey: .source)
        try c.encode(created_at, forKey: .created_at)
        try c.encode(last_used_at, forKey: .last_used_at)
        try c.encode(content_hash, forKey: .content_hash)
        try c.encode(preview_text, forKey: .preview_text)
        try c.encode(text_content, forKey: .text_content)
        try c.encode(storage_path, forKey: .storage_path)
        try c.encode(file_name, forKey: .file_name)
        try c.encode(mime_type, forKey: .mime_type)
        try c.encode(byte_size, forKey: .byte_size)
        try c.encode(board_ids, forKey: .board_ids)
        try c.encode(deleted_at, forKey: .deleted_at)
    }
}

/// The fields of an entry that change after it is uploaded.
struct EntryPatch: Encodable, Sendable {
    var last_used_at: Int64
    var board_ids: [String]
}

/// Supabase's HTTP APIs: PostgREST for the tables clipletLinux/crates/sync/setup.sql creates, and
/// Storage for files. The same calls as clipletLinux/crates/sync/src/supabase.rs.
///
/// The key goes in the `apikey` header. Legacy keys (JWTs, `eyJ…`) also go in `Authorization`;
/// the newer `sb_secret_…` ones must not.
struct SupabaseAPI: Sendable {
    static let bucket = "cliplet-media"
    let config: CloudConfig
    let session: URLSession

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral // nothing cached on disk
        config.timeoutIntervalForRequest = 60 // without any data moving
        config.timeoutIntervalForResource = 60 * 60
        config.httpAdditionalHeaders = ["User-Agent": "cliplet-ios"] // secret keys refuse browsers
        return URLSession(configuration: config)
    }

    /// Fails with `.setup` when the tables or the bucket are missing.
    func checkSetup() async throws {
        for table in Table.allCases {
            _ = try await send(request("GET", rest(table, [("select", "id"), ("limit", "1")])), .rest)
        }
        _ = try await send(request("GET", url("/storage/v1/bucket/\(Self.bucket)")), .bucket)
    }

    // MARK: Tables

    enum Table: String, CaseIterable {
        case devices = "cliplet_devices", boards = "cliplet_boards", entries = "cliplet_entries"
    }

    /// Rows with `server_seq` above `seq`, oldest change first.
    func rows<T: Decodable>(_ table: Table, after seq: Int64, limit: Int) async throws -> [T] {
        try decode(await send(request("GET", rest(table, [
            ("select", "*"), ("server_seq", "gt.\(seq)"), ("order", "server_seq.asc"), ("limit", "\(limit)"),
        ])), .rest))
    }

    func device(id: String) async throws -> RemoteDevice? {
        let rows: [RemoteDevice] = try decode(await send(
            request("GET", rest(.devices, [("select", "*"), ("id", "eq.\(id)")])), .rest))
        return rows.first
    }

    /// Inserts or updates by id. Returns the row as stored, which may be a tombstone if another
    /// device deleted it first.
    func upsert<T: Codable>(_ table: Table, _ row: T) async throws -> T {
        var r = try request("POST", rest(table, [("on_conflict", "id")]), json: row)
        r.setValue("resolution=merge-duplicates,return=representation", forHTTPHeaderField: "Prefer")
        let rows: [T] = try decode(await send(r, .rest))
        guard let stored = rows.first else { throw CloudError.rejected("The server returned no row.") }
        return stored
    }

    /// Changes an uploaded entry. Nil when there is no such row.
    func patch<T: Encodable>(entry id: String, _ values: T) async throws -> RemoteEntry? {
        var r = try request("PATCH", rest(.entries, [("id", "eq.\(id)")]), json: values)
        r.setValue("return=representation", forHTTPHeaderField: "Prefer")
        let rows: [RemoteEntry] = try decode(await send(r, .rest))
        return rows.first
    }

    // MARK: Files

    /// Uploads a file to the bucket, replacing any object with that name.
    func putObject(_ name: String, file: URL, mimeType: String) async throws {
        var r = try request("POST", object(name))
        r.setValue("true", forHTTPHeaderField: "x-upsert")
        r.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        let (data, response) = try await reach { try await session.upload(for: r, fromFile: file) }
        try check(data, response, .object)
    }

    /// Downloads an object to a temporary file, which the caller moves or deletes.
    func getObject(_ name: String) async throws -> URL {
        let r = try request("GET", object(name))
        let (file, response) = try await reach { try await session.download(for: r) }
        do {
            let failed = (response as? HTTPURLResponse).map { !(200..<300).contains($0.statusCode) } ?? true
            try check(failed ? (try? Data(contentsOf: file)) ?? Data() : Data(), response, .object)
            return file
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    /// Deleting an object that isn't there succeeds.
    func deleteObject(_ name: String) async throws {
        do {
            _ = try await send(request("DELETE", object(name)), .object)
        } catch CloudError.rejected(let m) where Self.isNotFound(m) {}
    }

    // MARK: Requests

    private func url(_ path: String, _ query: [(String, String)] = []) throws -> URL {
        var text = config.url + path
        if !query.isEmpty {
            var allowed = CharacterSet.urlQueryAllowed
            allowed.remove(charactersIn: "+&=;") // "+" would be read as a space
            text += "?" + query.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
                .joined(separator: "&")
        }
        guard let url = URL(string: text) else { throw CloudError.rejected("Invalid address: \(path)") }
        return url
    }

    private func rest(_ table: Table, _ query: [(String, String)]) throws -> URL {
        try url("/rest/v1/\(table.rawValue)", query)
    }

    private func object(_ name: String) throws -> URL {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._")
        return try url("/storage/v1/object/\(Self.bucket)/" + (name.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""))
    }

    private func request(_ method: String, _ url: URL) -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.setValue(config.key, forHTTPHeaderField: "apikey")
        if config.key.hasPrefix("eyJ") { r.setValue("Bearer \(config.key)", forHTTPHeaderField: "Authorization") }
        return r
    }

    private func request<T: Encodable>(_ method: String, _ url: URL, json: T) throws -> URLRequest {
        var r = request(method, url)
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONEncoder().encode(json)
        return r
    }

    private func reach<T>(_ call: () async throws -> T) async throws -> T {
        do {
            return try await call()
        } catch let e as URLError where e.code == .cancelled {
            throw CancellationError()
        } catch let e as URLError {
            throw CloudError.unreachable("Can't reach Supabase: \(e.localizedDescription)")
        }
    }

    private func send(_ r: URLRequest, _ what: What) async throws -> Data {
        let (data, response) = try await reach { try await session.data(for: r) }
        try check(data, response, what)
        return data
    }

    private func decode<T: Decodable>(_ data: Data) throws -> [T] {
        do {
            return try JSONDecoder().decode([T].self, from: data)
        } catch {
            throw CloudError.unreachable("Unexpected answer from Supabase.")
        }
    }

    // MARK: Errors

    /// Which API answered, to word the errors.
    enum What { case rest, bucket, object }

    private func check(_ data: Data, _ response: URLResponse, _ what: What) throws {
        guard let status = (response as? HTTPURLResponse)?.statusCode else {
            throw CloudError.unreachable("Unexpected answer from Supabase.")
        }
        if !(200..<300).contains(status) { throw Self.classify(status, data, what) }
    }

    /// PostgREST answers `{ code, message }`; Storage answers `{ statusCode, error, message }`,
    /// sometimes with HTTP 400 for a missing object.
    static func classify(_ status: Int, _ body: Data, _ what: What) -> CloudError {
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        func field(_ k: String) -> String { json[k] as? String ?? "" }
        let code = field("code")
        var message = field("message")
        if message.isEmpty { message = String(String(decoding: body, as: UTF8.self).prefix(300)) }
        let detail = message.isEmpty ? "HTTP \(status)" : "\(message) (HTTP \(status))"
        let run = "Run Cliplet's setup SQL (clipletLinux/crates/sync/setup.sql) in the project's SQL Editor."

        if status == 408 || status == 429 || status >= 500 {
            return .unreachable("Supabase isn't answering: \(detail)")
        }
        switch what {
        case .rest where ["PGRST205", "PGRST202", "42P01", "42883"].contains(code):
            return .setup("The Cliplet tables are missing from this project. \(run)")
        case .rest where code == "42501" || status == 403:
            return .auth("This key can't use the Cliplet tables: \(detail). Use the project's secret key (sb_secret_…), and run the setup SQL again if it already is.")
        case _ where status == 401:
            return .auth("Supabase refused the key: \(detail). Use the project's secret key (sb_secret_…).")
        case .bucket where status == 403, .object where status == 403:
            return .auth("This key can't use the project's file storage: \(detail). Use the secret key.")
        case .bucket:
            return .setup("The \(bucket) storage bucket is missing. \(run)")
        case .object where (field("error") + message).lowercased().contains("bucket"):
            return .setup("The \(bucket) storage bucket is missing. \(run)")
        case _ where status == 413 || field("statusCode") == "413":
            return .rejected("Larger than your Supabase project accepts (Storage settings).")
        default:
            return .rejected(detail)
        }
    }

    static func isNotFound(_ message: String) -> Bool {
        let m = message.lowercased()
        return m.contains("not found") || m.contains("not_found") || m.contains("http 404")
    }
}
