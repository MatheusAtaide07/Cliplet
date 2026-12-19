import Foundation

/// The six kinds a copied item can be. Raw values match the CHECK on `entries.kind`.
public enum Kind: String, CaseIterable, Sendable {
    case text, image, color, file, link, unknown
}

/// Result of classifying copied text.
public struct TextClass: Equatable, Sendable {
    public let kind: Kind
    /// What the history shows: normalized hex for a color, the URL for a link,
    /// the first characters for plain text.
    public let preview: String
}

/// Media type detection for the "type" search filter. A port of
/// clipletLinux/crates/core/src/classify.rs; keep the two in step.
public enum Classify {
    public static let previewChars = 200

    /// Classifies copied text as a color, a link or plain text.
    public static func classifyText(_ text: String) -> TextClass {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hex = parseColor(t) {
            return TextClass(kind: .color, preview: hex)
        }
        if isLink(t) {
            return TextClass(kind: .link, preview: t)
        }
        return TextClass(kind: .text, preview: previewOf(text))
    }

    /// The whole text must be one color: hex (#RGB, #RGBA, #RRGGBB, #RRGGBBAA), rgb()/rgba(),
    /// hsl()/hsla(), hwb() or a CSS name such as `red`. Returns it as lowercase hex.
    public static func parseColor(_ t: String) -> String? {
        if t.isEmpty || t.utf8.count > 100 || t.contains("\n") {
            return nil
        }
        // A bare hex string is not a color: that would turn words like "bad", "cafe" or "add"
        // into colors.
        if t.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
            return nil
        }
        return CSSColor.parse(t)?.hex
    }

    /// A single http(s) URL with a host and nothing around it.
    public static func isLink(_ t: String) -> Bool {
        if t.isEmpty || t.contains(where: { $0.isWhitespace }) {
            return false
        }
        guard let comps = URLComponents(string: t),
              let scheme = comps.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = comps.host, !host.isEmpty
        else { return false }
        return true
    }

    /// First `previewChars` characters, whitespace runs collapsed.
    public static func previewOf(_ text: String) -> String {
        var out = ""
        var count = 0
        for word in text.split(whereSeparator: { $0.isWhitespace }) {
            if !out.isEmpty {
                out.append(" ")
                count += 1
            }
            out.append(contentsOf: word)
            count += word.count
            if count >= previewChars { break }
        }
        return String(out.prefix(previewChars))
    }

    static let imageExts: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "bmp", "svg", "tif", "tiff", "avif", "heic", "heif",
        "ico", "jxl",
    ]

    public static func isImageExt(_ ext: String) -> Bool {
        imageExts.contains(ext.lowercased())
    }

    static let mimeExt: [(String, String)] = [
        ("image/png", "png"),
        ("image/jpeg", "jpg"),
        ("image/gif", "gif"),
        ("image/webp", "webp"),
        ("image/bmp", "bmp"),
        ("image/svg+xml", "svg"),
        ("image/tiff", "tiff"),
        ("image/avif", "avif"),
        ("image/heic", "heic"),
        ("image/heif", "heif"),
        ("image/x-icon", "ico"),
        ("image/jxl", "jxl"),
        ("text/plain", "txt"),
        ("text/html", "html"),
        ("text/csv", "csv"),
        ("text/markdown", "md"),
        ("application/pdf", "pdf"),
        ("application/json", "json"),
        ("application/zip", "zip"),
        ("application/gzip", "gz"),
        ("application/xml", "xml"),
        ("audio/mpeg", "mp3"),
        ("audio/ogg", "ogg"),
        ("audio/wav", "wav"),
        ("audio/flac", "flac"),
        ("video/mp4", "mp4"),
        ("video/webm", "webm"),
        ("video/x-matroska", "mkv"),
    ]

    /// File extension for a MIME type (`image/png` → `png`); `bin` when unknown.
    public static func extForMime(_ mime: String) -> String {
        let base = mime.split(separator: ";", maxSplits: 1).first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return mimeExt.first { $0.0.caseInsensitiveCompare(base) == .orderedSame }?.1 ?? "bin"
    }

    /// MIME type for a file extension (`JPEG` → `image/jpeg`); `application/octet-stream` when unknown.
    public static func mimeForExt(_ ext: String) -> String {
        var e = ext.lowercased()
        if e == "jpeg" { e = "jpg" }
        if e == "tif" { e = "tiff" }
        return mimeExt.first { $0.1 == e }?.0 ?? "application/octet-stream"
    }

    /// An extension safe to use in `media/<id>.<ext>`: lowercase ASCII letters and digits,
    /// otherwise `bin` (same rule as the Linux daemon's `file_item`).
    public static func storedExt(_ ext: String?) -> String {
        guard let e = ext?.lowercased(), !e.isEmpty,
              e.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        else { return "bin" }
        return e
    }
}
