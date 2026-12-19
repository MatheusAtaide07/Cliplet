import CryptoKit
import Foundation

/// `entries.content_hash`: how duplicates are recognized. Plain SHA-256 (hex) of the content
/// bytes, exactly like clipletLinux/crates/core/src/hash.rs, so the same content gets the same
/// hash on every device. (The design doc wants HMAC-SHA256 with a space key later; switch both
/// apps together.)
public struct ContentHasher {
    private var sha = SHA256()

    public init() {}

    public mutating func update(_ data: Data) {
        sha.update(data: data)
    }

    public func finish() -> String {
        Array(sha.finalize()).hexString
    }

    public static func hash(_ data: Data) -> String {
        var h = ContentHasher()
        h.update(data)
        return h.finish()
    }

    public static func hash(text: String) -> String {
        hash(Data(text.utf8))
    }
}

extension Sequence where Element == UInt8 {
    /// Lowercase hex, two digits per byte.
    var hexString: String {
        let digits = Array("0123456789abcdef")
        var out = ""
        for b in self {
            out.append(digits[Int(b >> 4)])
            out.append(digits[Int(b & 0x0F)])
        }
        return out
    }
}
