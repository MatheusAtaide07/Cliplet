import Foundation
import Security

/// Everything needed to reach the user's own Supabase project: its URL, kept in the `settings`
/// table like on Linux, and its secret key, kept in the Keychain. The key gives full access to
/// the project, which is fine here: each user hosts their own and enters their own key.
public struct CloudConfig: Equatable, Sendable, CustomStringConvertible {
    public static let urlSetting = "cloud_project_url"

    /// `scheme://host[:port]`, without a trailing slash.
    public let url: String
    /// `sb_secret_…`, or the legacy `service_role` key.
    public let key: String

    public var description: String { "CloudConfig(\(url))" } // never print the key

    public enum Invalid: LocalizedError, Equatable {
        case url, notHTTPS, extraPath, noKey, publishableKey

        public var errorDescription: String? {
            switch self {
            case .url: "Enter the project URL, like https://abcd1234.supabase.co."
            case .notHTTPS: "The project URL must start with https://, as the key is sent with every request."
            case .extraPath: "Use the project URL alone, like https://abcd1234.supabase.co, without anything after it."
            case .noKey: "Enter the project's secret key (sb_secret_…)."
            case .publishableKey: "That is the publishable (anon) key, which can't reach Cliplet's tables. Use the secret key (sb_secret_…)."
            }
        }
    }

    /// Checks what the user typed, with the rules of clipletLinux/crates/sync/src/config.rs.
    public init(url: String, key: String) throws {
        self.url = try Self.normalize(url)
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.unicodeScalars.allSatisfy({ (33...126).contains($0.value) }) else { throw Invalid.noKey }
        if key.hasPrefix("sb_publishable_") || Self.jwtRole(key) == "anon" { throw Invalid.publishableKey }
        self.key = key
    }

    static func normalize(_ text: String) throws -> String {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard let parts = URLComponents(string: text), let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil else { throw Invalid.url }
        // Plain http only for a Supabase running on this machine.
        switch parts.scheme?.lowercased() {
        case "https": break
        case "http" where ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host): break
        default: throw Invalid.notHTTPS
        }
        guard parts.path.isEmpty || parts.path == "/", parts.query == nil, parts.fragment == nil else {
            throw Invalid.extraPath
        }
        return "\(parts.scheme!.lowercased())://\(host)" + (parts.port.map { ":\($0)" } ?? "")
    }

    /// Legacy keys are JWTs that say their role.
    private static func jwtRole(_ key: String) -> String? {
        let parts = key.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var body = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        body += String(repeating: "=", count: (4 - body.count % 4) % 4)
        guard let data = Data(base64Encoded: body),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json["role"] as? String
    }
}

/// Keeps the project's secret key.
public protocol KeyStore: Sendable {
    func load() throws -> String?
    func save(_ key: String) throws
    func delete() throws
}

public struct KeychainError: LocalizedError {
    let status: OSStatus
    public var errorDescription: String? {
        "Keychain error: \(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")"
    }
}

/// One Keychain item, for this device only: not synced to iCloud, nor restored on another device.
public struct KeychainKeyStore: KeyStore {
    public init() {}

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.matheusataide.cliplet", kSecAttrAccount: "cloud-api-key"]
    }

    public func load() throws -> String? {
        var q = query
        q[kSecReturnData] = true
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else { throw KeychainError(status: status) }
        return String(decoding: data, as: UTF8.self)
    }

    public func save(_ key: String) throws {
        let data = Data(key.utf8)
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
