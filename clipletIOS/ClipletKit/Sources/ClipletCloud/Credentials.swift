import Foundation
import Security

/// Where the user's Supabase project is. Neither value is secret: on its own the key opens nothing.
public struct ProjectConfig: Codable, Equatable, Sendable {
    public let url: URL
    /// Publishable key (`sb_publishable_…`) or the legacy anon key.
    public let apiKey: String

    public enum Invalid: LocalizedError, Equatable {
        case url, notHTTPS, noKey, secretKey

        public var errorDescription: String? {
            switch self {
            case .url: "Enter the project URL, like https://abcd1234.supabase.co."
            case .notHTTPS: "The project URL must start with https://."
            case .noKey: "Enter the project's publishable key (or the legacy anon key)."
            case .secretKey: "That is a secret key. It gives full access to the project, so never put it in an app. Use the publishable key."
            }
        }
    }

    /// Checks what the user typed or scanned.
    public init(url text: String, apiKey key: String) throws {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard let parts = URLComponents(string: text), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil else { throw Invalid.url }
        let scheme = parts.scheme?.lowercased()
        // Plain http only for a Supabase running on this machine.
        guard scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1"].contains(host)) else {
            throw Invalid.notHTTPS
        }
        guard host.contains(".") || host == "localhost" else { throw Invalid.url }
        var base = URLComponents()
        base.scheme = scheme
        base.host = host
        base.port = parts.port
        guard let url = base.url else { throw Invalid.url }

        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.allSatisfy({ $0.isASCII && !$0.isWhitespace }) else { throw Invalid.noKey }
        if key.hasPrefix("sb_secret_") || Self.jwtRole(key) == "service_role" { throw Invalid.secretKey }
        self.url = url
        self.apiKey = key
    }

    private static func jwtRole(_ key: String) -> String? {
        let parts = key.split(separator: ".")
        guard parts.count == 3, let body = Data(base64URL: String(parts[1])),
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return json["role"] as? String
    }
}

/// What this device needs to use its space. The token and the space key are secrets: they live
/// in the Keychain only, never in SQLite.
public struct SpaceCredentials: Codable, Equatable, Sendable {
    public var project: ProjectConfig
    public var deviceId: String
    /// 32 random bytes, sent in `x-device-token`. The server only stores its SHA-256.
    var token: String
    var spaceKey: Data
    /// False from just before the device asks to be enrolled until the server's answer arrives.
    var enrolled: Bool
    /// A new recovery code, kept until the user confirms they saved it.
    var unsavedRecoveryCode: String?

    static func newToken() -> String { Sodium.random(32).base64URL }
}

public protocol CredentialStore: Sendable {
    func load() throws -> SpaceCredentials?
    func save(_ credentials: SpaceCredentials) throws
    func delete() throws
}

public struct KeychainError: LocalizedError {
    let status: OSStatus
    public var errorDescription: String? {
        "Keychain error: \(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")"
    }
}

/// One Keychain item, never synced to iCloud nor restored onto another device: each device has
/// its own token.
public struct KeychainCredentialStore: CredentialStore {
    private let service: String

    public init(service: String = "com.matheusataide.cliplet.space") { self.service = service }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "space"]
    }

    public func load() throws -> SpaceCredentials? {
        var q = query
        q[kSecReturnData] = true
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else { throw KeychainError(status: status) }
        return try JSONDecoder().decode(SpaceCredentials.self, from: data)
    }

    public func save(_ credentials: SpaceCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query
            q[kSecValueData] = data
            q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

/// What the pairing QR code carries: everything a new device needs, space key included. That is
/// why it is only ever shown on screen and scanned, never sent or copied.
public struct PairingPayload: Equatable, Sendable {
    public enum Invalid: LocalizedError {
        case notCliplet
        public var errorDescription: String? { "That isn't a Cliplet pairing code." }
    }

    public let project: ProjectConfig
    let code: String
    let spaceKey: Data

    private struct Wire: Codable { var u: String, k: String, c: String, s: String }
    private static let prefix = "cliplet-pair:1:"

    init(project: ProjectConfig, code: String, spaceKey: Data) {
        self.project = project
        self.code = code
        self.spaceKey = spaceKey
    }

    public var text: String {
        let wire = Wire(u: project.url.absoluteString, k: project.apiKey, c: code, s: spaceKey.base64URL)
        return Self.prefix + ((try? JSONEncoder().encode(wire)) ?? Data()).base64URL
    }

    public init(parsing text: String) throws {
        guard text.hasPrefix(Self.prefix),
              let data = Data(base64URL: String(text.dropFirst(Self.prefix.count))),
              let wire = try? JSONDecoder().decode(Wire.self, from: data),
              let key = Data(base64URL: wire.s), key.count == SpaceCrypto.keyBytes, wire.c.utf8.count >= 43
        else { throw Invalid.notCliplet }
        project = try ProjectConfig(url: wire.u, apiKey: wire.k)
        code = wire.c
        spaceKey = key
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL text: String) {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        s += String(repeating: "=", count: (4 - s.count % 4) % 4)
        self.init(base64Encoded: s)
    }
}
