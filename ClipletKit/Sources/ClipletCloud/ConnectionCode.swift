import Foundation

/// The project and its key as the text of a QR code, so a phone can connect without typing them:
/// `cliplet:connect?v=1&d=` and base64url (no padding) of `{"key":"…","url":"…"}`.
///
/// Not plain text, which a camera app may offer to search the web for, key and all. And no app opens
/// `cliplet:` links: the code is only for the scanner in Cliplet.
extension CloudConfig {
    private static let codePrefix = "cliplet:connect?v="

    private struct Payload: Codable {
        let url: String
        let key: String
    }

    public enum InvalidCode: LocalizedError, Equatable {
        case notCliplet, newerVersion

        public var errorDescription: String? {
            switch self {
            case .notCliplet: "That isn't a Cliplet code. On your Mac, open Settings → Cloud sync → Connect a phone."
            case .newerVersion: "That code is from a newer Cliplet. Update Cliplet on this device first."
            }
        }
    }

    public func connectionCode() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(Payload(url: url, key: key)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return Self.codePrefix + "1&d=" + data
    }

    /// Checks what is in the code like what is typed: anyone can make one.
    public init(connectionCode code: String) throws {
        guard code.hasPrefix(Self.codePrefix) else { throw InvalidCode.notCliplet }
        let rest = code.dropFirst(Self.codePrefix.count)
        guard rest.hasPrefix("1&d=") else {
            throw (Int(rest.prefix { $0 != "&" }) ?? 0) > 1 ? InvalidCode.newerVersion : .notCliplet
        }
        var text = rest.dropFirst(4).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        guard let data = Data(base64Encoded: text), let payload = try? JSONDecoder().decode(Payload.self, from: data)
        else { throw InvalidCode.notCliplet }
        try self.init(url: payload.url, key: payload.key)
    }

    /// A Supabase running on this machine, which no other device can reach.
    public static func isLocal(_ url: String) -> Bool { url.hasPrefix("http://") }
}
