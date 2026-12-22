import Clibsodium
import CryptoKit
import Foundation

public enum CryptoError: LocalizedError, Equatable {
    case unavailable
    case cannotDecrypt
    case badRecoveryCode

    public var errorDescription: String? {
        switch self {
        case .unavailable: "Encryption is not available on this device."
        case .cannotDecrypt: "This content couldn't be decrypted with this space's key."
        case .badRecoveryCode: "That doesn't look like a complete recovery code."
        }
    }
}

enum Sodium {
    static let isReady = sodium_init() >= 0

    static func random(_ count: Int) -> Data {
        var out = Data(count: count)
        out.withUnsafeMutableBytes { randombytes_buf($0.baseAddress!, count) }
        return out
    }
}

func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
func sha256(_ text: String) -> Data { sha256(Data(text.utf8)) }

/// Encrypts what goes to the cloud with keys derived from the space key, which only the paired
/// devices have. The formats are written down in development/supabase/README.md, for the other apps.
///
/// Every value is bound to the row and column it belongs to (`context`), so the server can't
/// pass one entry's content off as another's.
public struct SpaceCrypto: Sendable {
    public static let keyBytes = 32
    /// Nonce and tag added to every sealed value (the cloud schema allows for 40 bytes).
    public static let overhead = 24 + 16
    static let chunk = 64 * 1024

    private let content: [UInt8]
    private let hash: SymmetricKey

    public init(spaceKey: Data) {
        content = Self.derive(spaceKey, "cliplet/content/v1")
        hash = SymmetricKey(data: Self.derive(spaceKey, "cliplet/hash/v1"))
    }

    static func derive(_ secret: Data, _ label: String) -> [UInt8] {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), info: Data(label.utf8),
                               outputByteCount: 32).withUnsafeBytes { Array($0) }
    }

    public static func context(entry id: String, _ field: String) -> String { "entries/\(id)/\(field)" }
    public static func context(board id: String) -> String { "boards/\(id)/name" }

    /// `content_hmac`: the same for the same content on every device of the space. It is keyed
    /// over the hex SHA-256 the apps already store in `content_hash`.
    public func contentHmac(sha256Hex: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(sha256Hex.utf8), using: hash)
            .map { String(format: "%02x", $0) }.joined()
    }

    public func seal(_ plain: Data, _ context: String) throws -> Data {
        try Self.seal(plain, key: content, context)
    }

    public func open(_ sealed: Data, _ context: String) throws -> Data {
        try Self.open(sealed, key: content, context)
    }

    /// XChaCha20-Poly1305 (IETF): `nonce (24) || ciphertext || tag (16)`.
    static func seal(_ plain: Data, key: [UInt8], _ context: String) throws -> Data {
        guard Sodium.isReady else { throw CryptoError.unavailable }
        let nonce = [UInt8](Sodium.random(24)), message = [UInt8](plain), aad = [UInt8](context.utf8)
        var out = [UInt8](repeating: 0, count: message.count + 16)
        var length: UInt64 = 0
        guard crypto_aead_xchacha20poly1305_ietf_encrypt(
            &out, &length, message, UInt64(message.count), aad, UInt64(aad.count), nil, nonce, key) == 0
        else { throw CryptoError.unavailable }
        return Data(nonce) + Data(out.prefix(Int(length)))
    }

    static func open(_ sealed: Data, key: [UInt8], _ context: String) throws -> Data {
        guard Sodium.isReady else { throw CryptoError.unavailable }
        guard sealed.count >= overhead else { throw CryptoError.cannotDecrypt }
        let nonce = [UInt8](sealed.prefix(24)), body = [UInt8](sealed.dropFirst(24)), aad = [UInt8](context.utf8)
        var out = [UInt8](repeating: 0, count: max(1, body.count - 16))
        var length: UInt64 = 0
        guard crypto_aead_xchacha20poly1305_ietf_decrypt(
            &out, &length, nil, body, UInt64(body.count), aad, UInt64(aad.count), nonce, key) == 0
        else { throw CryptoError.cannotDecrypt }
        return Data(out.prefix(Int(length)))
    }

    // MARK: - Files

    /// Encrypts a file in 64 KB chunks (libsodium's secretstream, XChaCha20-Poly1305), so big
    /// files never have to fit in memory: `header (24) || chunk + 17 bytes || …`. The last chunk
    /// is tagged FINAL, so a file cut short doesn't decrypt.
    public func sealFile(_ source: URL, to dest: URL, _ context: String) throws {
        guard Sodium.isReady else { throw CryptoError.unavailable }
        try Self.withFiles(source, dest) { input, output in
            var state = crypto_secretstream_xchacha20poly1305_state()
            var header = [UInt8](repeating: 0, count: 24)
            guard crypto_secretstream_xchacha20poly1305_init_push(&state, &header, content) == 0
            else { throw CryptoError.unavailable }
            try output.write(contentsOf: Data(header))
            let aad = [UInt8](context.utf8)
            var next = try Self.read(input, Self.chunk)
            var done = false
            while !done {
                let current = next
                next = current.count == Self.chunk ? try Self.read(input, Self.chunk) : []
                done = next.isEmpty
                var out = [UInt8](repeating: 0, count: current.count + 17)
                let tag: UInt8 = done ? 3 : 0 // TAG_FINAL : TAG_MESSAGE
                guard crypto_secretstream_xchacha20poly1305_push(
                    &state, &out, nil, current, UInt64(current.count), aad, UInt64(aad.count), tag) == 0
                else { throw CryptoError.unavailable }
                try output.write(contentsOf: Data(out))
            }
        }
    }

    public func openFile(_ source: URL, to dest: URL, _ context: String) throws {
        guard Sodium.isReady else { throw CryptoError.unavailable }
        try Self.withFiles(source, dest) { input, output in
            var state = crypto_secretstream_xchacha20poly1305_state()
            let header = try Self.read(input, 24)
            guard header.count == 24,
                  crypto_secretstream_xchacha20poly1305_init_pull(&state, header, content) == 0
            else { throw CryptoError.cannotDecrypt }
            let aad = [UInt8](context.utf8)
            var tag: UInt8 = 0
            while tag != 3 {
                let current = try Self.read(input, Self.chunk + 17)
                guard current.count >= 17 else { throw CryptoError.cannotDecrypt }
                var out = [UInt8](repeating: 0, count: max(1, current.count - 17))
                guard crypto_secretstream_xchacha20poly1305_pull(
                    &state, &out, nil, &tag, current, UInt64(current.count), aad, UInt64(aad.count)) == 0
                else { throw CryptoError.cannotDecrypt }
                try output.write(contentsOf: Data(out.prefix(current.count - 17)))
            }
            guard try Self.read(input, 1).isEmpty else { throw CryptoError.cannotDecrypt }
        }
    }

    private static func read(_ file: FileHandle, _ count: Int) throws -> [UInt8] {
        var out = [UInt8]()
        while out.count < count, let part = try file.read(upToCount: count - out.count), !part.isEmpty {
            out.append(contentsOf: part)
        }
        return out
    }

    /// Opens both files and removes `dest` if anything fails.
    private static func withFiles(_ source: URL, _ dest: URL,
                                  _ body: (FileHandle, FileHandle) throws -> Void) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: dest.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: dest.path])
        }
        do {
            let output = try FileHandle(forWritingTo: dest)
            defer { try? output.close() }
            try body(input, output)
        } catch {
            try? FileManager.default.removeItem(at: dest)
            throw error
        }
    }
}

/// The recovery code: 256 random bits the user writes down. It enrolls a device and unlocks the
/// space key when no paired device is at hand.
public struct RecoveryCode: Equatable, Sendable {
    static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ") // Crockford: no I, L, O, U
    static let length = 52

    let bytes: Data

    init(bytes: Data) { self.bytes = bytes }

    static func generate() -> RecoveryCode { RecoveryCode(bytes: Sodium.random(32)) }

    /// `XXXX-XXXX-…`, 13 groups of 4.
    public var formatted: String {
        var out = "", buffer = 0, bits = 0, count = 0
        func emit(_ value: Int) {
            if count > 0 && count % 4 == 0 { out.append("-") }
            out.append(Self.alphabet[value])
            count += 1
        }
        for b in bytes {
            buffer = (buffer << 8 | Int(b)) & 0xFFFF
            bits += 8
            while bits >= 5 {
                emit(buffer >> (bits - 5) & 31)
                bits -= 5
            }
        }
        if bits > 0 { emit(buffer << (5 - bits) & 31) }
        return out
    }

    /// Reads a code as typed: any case, any spaces or dashes, and I/L/O for 1/1/0.
    public init(parsing text: String) throws {
        var out = Data(), buffer = 0, bits = 0, count = 0
        for ch in text.uppercased() where !ch.isWhitespace && !"-–—".contains(ch) {
            let c: Character = ch == "O" ? "0" : (ch == "I" || ch == "L") ? "1" : ch
            guard let v = Self.alphabet.firstIndex(of: c) else { throw CryptoError.badRecoveryCode }
            buffer = (buffer << 5 | v) & 0xFFFF
            bits += 5
            count += 1
            if bits >= 8 {
                out.append(UInt8(buffer >> (bits - 8) & 255))
                bits -= 8
            }
        }
        // 52 characters carry 260 bits: the last 4 must be zero.
        guard count == Self.length, out.count == 32, buffer & 0xF == 0 else { throw CryptoError.badRecoveryCode }
        bytes = out
    }

    /// Shows the server that we have the code without letting it derive the wrapping key.
    var proof: Data { Data(SpaceCrypto.derive(bytes, "verify")) }

    /// Argon2id parameters, stored next to the wrapped key.
    struct KDF: Codable, Equatable, Sendable {
        var alg = "argon2id"
        var m_kib = 65536
        var t = 3
        var p = 1
    }

    private static let context = "cliplet/space-key/v1"

    private func wrappingKey(salt: Data, _ kdf: KDF) throws -> [UInt8] {
        // The parameters come from the server: refuse ones that would exhaust the device.
        guard Sodium.isReady, kdf.alg == "argon2id", kdf.p == 1, salt.count == 16,
              (1...10).contains(kdf.t), (8192...262_144).contains(kdf.m_kib)
        else { throw CryptoError.unavailable }
        let secret = bytes.map { CChar(bitPattern: $0) }
        var key = [UInt8](repeating: 0, count: 32)
        guard crypto_pwhash(&key, 32, secret, UInt64(secret.count), [UInt8](salt), UInt64(kdf.t),
                            kdf.m_kib * 1024, crypto_pwhash_ALG_ARGON2ID13) == 0
        else { throw CryptoError.unavailable }
        return key
    }

    struct Wrapped: Sendable {
        var key: Data
        var salt: Data
        var kdf: KDF
    }

    func wrap(spaceKey: Data) throws -> Wrapped {
        let salt = Sodium.random(16), kdf = KDF()
        let key = try SpaceCrypto.seal(spaceKey, key: wrappingKey(salt: salt, kdf), Self.context)
        return Wrapped(key: key, salt: salt, kdf: kdf)
    }

    func unwrap(_ w: Wrapped) throws -> Data {
        let key = try SpaceCrypto.open(w.key, key: wrappingKey(salt: w.salt, w.kdf), Self.context)
        guard key.count == SpaceCrypto.keyBytes else { throw CryptoError.cannotDecrypt }
        return key
    }
}
