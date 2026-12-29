import Foundation

/// What several entries become when they are copied together, in order. Texts next to each other
/// are one text, each on its own line.
public enum ClipPart: Equatable, Sendable {
    case text(String)
    /// A stored file, and the name to give it: its own, not the entry's id.
    case file(URL, name: String)

    public static func parts(of sources: [ClipSource], store: Store) throws -> [ClipPart] {
        var parts: [ClipPart] = []
        for (index, source) in sources.enumerated() {
            let url = source.filePath.flatMap(store.mediaURL)
            switch source.kind {
            case .text, .link, .color:
                guard let text = try source.textContent ?? url.map({ try String(contentsOf: $0, encoding: .utf8) })
                else { throw ClipletError.invalidMediaPath }
                if case .text(let before) = parts.last {
                    parts[parts.count - 1] = .text(before + "\n" + text)
                } else {
                    parts.append(.text(text))
                }
            case .image, .file, .unknown:
                guard let url else { throw ClipletError.invalidMediaPath }
                let name = source.fileName.map { ($0 as NSString).lastPathComponent } ?? ""
                let usable = !["", "/", ".", ".."].contains(name)
                parts.append(.file(url, name: usable ? name
                    : "\(source.kind == .image ? "Image" : "File") \(index + 1).\(url.pathExtension)"))
            }
        }
        return parts
    }
}
