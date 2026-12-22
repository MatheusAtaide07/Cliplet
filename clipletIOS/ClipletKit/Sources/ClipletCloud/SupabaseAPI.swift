import Foundation

public enum CloudError: LocalizedError, Equatable {
    /// The device's token doesn't work (any more): it was removed from the space.
    case notAuthorized
    /// No answer from the server; worth trying again later.
    case unreachable(String)
    /// The server refused the request.
    case refused(status: Int, code: String?, message: String)
    case tooLarge
    case badResponse
    case notConnected

    public var errorDescription: String? {
        switch self {
        case .notAuthorized: "This device was removed from the space."
        case .unreachable(let why): "Couldn't reach the cloud: \(why)"
        case .refused(404, "PGRST202", _), .refused(404, "PGRST205", _), .refused(404, "42P01", _):
            "The Cliplet tables are missing from this Supabase project. Run the SQL files in development/supabase/migrations first."
        case .refused(let status, _, let message): "The cloud refused the request: \(message) (\(status))"
        case .tooLarge: "The file is larger than this Supabase project accepts."
        case .badResponse: "The cloud sent an answer Cliplet doesn't understand."
        case .notConnected: "This device isn't connected to a cloud space."
        }
    }

    /// Trying the same request again later can work.
    var isTemporary: Bool {
        switch self {
        case .unreachable: true
        case .refused(let status, _, _): status >= 500 || status == 408 || status == 429
        default: false
        }
    }
}

/// The few Supabase calls the sync needs, over plain HTTPS.
struct SupabaseAPI: Sendable {
    let project: ProjectConfig
    let token: String?
    let session: URLSession

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral // nothing cached on disk
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        return URLSession(configuration: config)
    }

    private func url(_ path: String, _ query: [(String, String)] = []) throws -> URL {
        guard var parts = URLComponents(string: project.url.absoluteString + path) else { throw CloudError.badResponse }
        if !query.isEmpty {
            // "+" would be read as a space by the server.
            var allowed = CharacterSet.urlQueryAllowed
            allowed.remove(charactersIn: "+&=;")
            parts.percentEncodedQuery = query.map { k, v in
                "\(k)=\(v.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
            }.joined(separator: "&")
        }
        guard let url = parts.url else { throw CloudError.badResponse }
        return url
    }

    private func request(_ method: String, _ url: URL) -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.setValue(project.apiKey, forHTTPHeaderField: "apikey")
        if let token { r.setValue(token, forHTTPHeaderField: "x-device-token") }
        return r
    }

    private func check(_ data: Data, _ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw CloudError.badResponse }
        if (200..<300).contains(http.statusCode) { return }
        struct Body: Decodable { var code: String?; var message: String?; var statusCode: String? }
        let body = try? JSONDecoder().decode(Body.self, from: data)
        if body?.message == "device not authorized" { throw CloudError.notAuthorized }
        // Storage reports some errors as a 400 with the real status inside.
        if http.statusCode == 413 || body?.statusCode == "413" { throw CloudError.tooLarge }
        throw CloudError.refused(status: http.statusCode, code: body?.code,
                                 message: body?.message ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
    }

    private func send(_ r: URLRequest) async throws -> Data {
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: r)
        } catch let e as URLError where e.code != .cancelled {
            throw CloudError.unreachable(e.localizedDescription)
        }
        try check(data, response)
        return data
    }

    private func decode<T: Decodable>(_: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw CloudError.badResponse }
    }

    // MARK: PostgREST

    func select<T: Decodable>(_ table: String, _ query: [(String, String)]) async throws -> [T] {
        try decode([T].self, await send(request("GET", url("/rest/v1/\(table)", query))))
    }

    private struct Seq: Decodable { var server_seq: Int64 }

    /// Inserts a row unless its id is already there (a retry after a lost answer). Returns the
    /// new `server_seq`, or nil if the row existed.
    func insert<T: Encodable>(_ table: String, _ row: T) async throws -> Int64? {
        var r = request("POST", try url("/rest/v1/\(table)", [("select", "server_seq")]))
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.setValue("resolution=ignore-duplicates,return=representation", forHTTPHeaderField: "prefer")
        r.httpBody = try JSONEncoder().encode(row)
        return try decode([Seq].self, await send(r)).first?.server_seq
    }

    func update<T: Encodable>(_ table: String, id: String, _ values: T) async throws {
        var r = request("PATCH", try url("/rest/v1/\(table)", [("id", "eq.\(id)")]))
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.setValue("return=minimal", forHTTPHeaderField: "prefer")
        r.httpBody = try JSONEncoder().encode(values)
        _ = try await send(r)
    }

    struct NoArguments: Encodable {}

    @discardableResult
    func rpc<A: Encodable>(_ name: String, _ arguments: A = NoArguments()) async throws -> Data {
        var r = request("POST", try url("/rest/v1/rpc/\(name)"))
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.httpBody = try JSONEncoder().encode(arguments)
        return try await send(r)
    }

    func rpc<A: Encodable, T: Decodable>(_ name: String, _ arguments: A, returning: T.Type) async throws -> T {
        try decode(T.self, await rpc(name, arguments))
    }

    // MARK: Files, through the "media" Edge Function

    private struct MediaRequest: Encodable { var action: String; var entry_id: String? }
    private struct MediaLink: Decodable { var path: String }

    private func media(_ action: String, _ id: String? = nil) async throws -> Data {
        var r = request("POST", try url("/functions/v1/media"))
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.httpBody = try JSONEncoder().encode(MediaRequest(action: action, entry_id: id))
        return try await send(r)
    }

    /// A signed link, always on the project's own host.
    private func link(_ data: Data) throws -> URL {
        let path = try decode(MediaLink.self, data).path
        guard path.hasPrefix("/storage/v1/"), let url = URL(string: project.url.absoluteString + path)
        else { throw CloudError.badResponse }
        return url
    }

    /// Uploads an encrypted file. A 409 means an earlier try got through.
    func upload(_ file: URL, entryId: String) async throws {
        let target: URL
        do {
            target = try link(await media("upload_url", entryId))
        } catch CloudError.refused(409, _, _) {
            return
        }
        var r = URLRequest(url: target)
        r.httpMethod = "PUT"
        r.setValue("application/octet-stream", forHTTPHeaderField: "content-type")
        r.setValue("true", forHTTPHeaderField: "x-upsert")
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.upload(for: r, fromFile: file)
        } catch let e as URLError where e.code != .cancelled {
            throw CloudError.unreachable(e.localizedDescription)
        }
        try check(data, response)
    }

    /// Downloads an encrypted file to a temporary location the caller deletes.
    func download(entryId: String) async throws -> URL {
        let source = try link(await media("download_url", entryId))
        let file: URL, response: URLResponse
        do {
            (file, response) = try await session.download(from: source)
        } catch let e as URLError where e.code != .cancelled {
            throw CloudError.unreachable(e.localizedDescription)
        }
        do {
            try check(Data(), response)
            return file
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    func collectGarbage() async throws { _ = try await media("gc") }
}

// MARK: - Wire types

/// `bytea` in PostgREST's JSON: `\x` and hex, both ways.
struct Bytea: Codable, Equatable, Sendable {
    var data: Data

    init(_ data: Data) { self.data = data }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let text = try c.decode(String.self)
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: c - 48
            case 97...102: c - 87
            case 65...70: c - 55
            default: nil
            }
        }
        let hex = Array(text.utf8)
        guard hex.count % 2 == 0, hex.starts(with: [92, 120]) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "not bytea")
        }
        var out = Data(capacity: hex.count / 2)
        for i in stride(from: 2, to: hex.count, by: 2) {
            guard let hi = nibble(hex[i]), let lo = nibble(hex[i + 1]) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "not hex")
            }
            out.append(hi << 4 | lo)
        }
        data = out
    }

    func encode(to encoder: Encoder) throws {
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = [92, 120]
        out.reserveCapacity(2 + data.count * 2)
        for b in data {
            out.append(digits[Int(b >> 4)])
            out.append(digits[Int(b & 15)])
        }
        var c = encoder.singleValueContainer()
        try c.encode(String(decoding: out, as: UTF8.self))
    }
}

/// `timestamptz` as epoch milliseconds, the unit of the local database. Postgres prints 0 to 6
/// fraction digits, which `ISO8601DateFormatter` doesn't take.
struct Timestamp: Codable, Equatable, Sendable {
    var ms: Int64

    init(ms: Int64) { self.ms = ms }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let text = try c.decode(String.self)
        guard let ms = Self.parse(text) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "not a timestamp: \(text)")
        }
        self.ms = ms
    }

    static func parse(_ text: String) -> Int64? {
        var text = text, fraction: Int64 = 0
        if let dot = text.firstIndex(of: ".") {
            let digits = text[text.index(after: dot)...].prefix(while: \.isNumber)
            guard let value = Int64((digits + "000").prefix(3)) else { return nil }
            fraction = value
            text.removeSubrange(dot..<digits.endIndex)
        }
        guard let date = ISO8601DateFormatter().date(from: text) else { return nil }
        return Int64(date.timeIntervalSince1970) * 1000 + fraction
    }

    func encode(to encoder: Encoder) throws {
        // Written by hand: going through a floating-point Date could lose a millisecond.
        let seconds = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(ms / 1000)))
        var c = encoder.singleValueContainer()
        try c.encode(seconds.dropLast() + String(format: ".%03dZ", ms % 1000)) // "…:28Z" -> "…:28.776Z"
    }
}
