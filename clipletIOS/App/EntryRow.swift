import ClipletKit
import ImageIO
import SwiftUI
import UIKit

/// One history entry: an icon, color swatch or thumbnail, the preview, and kind · size · time.
struct EntryRow: View {
    let entry: EntrySummary
    let imageURL: URL?
    var boards: [Board] = []

    var body: some View {
        HStack(spacing: 12) {
            leading
                .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .lineLimit(2)
                HStack(spacing: 5) {
                    ForEach(boards) { board in
                        Circle()
                            .fill(Color(hex: board.color) ?? .gray)
                            .frame(width: 8, height: 8)
                            .accessibilityLabel("Board \(board.name)")
                    }
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let error = entry.syncError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            cloudState
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint(entry.needsDownload ? "Downloads it and copies it to the clipboard" : "Copies it to the clipboard")
    }

    /// Where the entry is. Nothing for entries that are only on this device, the usual case.
    @ViewBuilder
    private var cloudState: some View {
        switch entry.syncStatus {
        case .localOnly, .pendingRemoteDelete: EmptyView()
        case .pendingUpload: cloudIcon("arrow.up.circle", "Waiting to be sent")
        case .synced: cloudIcon("checkmark.icloud", "In the cloud")
        case .remoteOnly: cloudIcon("icloud.and.arrow.down", "Only in the cloud")
        case .pendingDownload: ProgressView().controlSize(.small)
        }
    }

    private func cloudIcon(_ name: String, _ label: String) -> some View {
        Image(systemName: name)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .accessibilityLabel(label)
    }

    @ViewBuilder
    private var leading: some View {
        switch entry.kind {
        case .color:
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(hex: entry.previewText) ?? .gray)
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(.separator)))
        case .image:
            if let imageURL {
                Thumbnail(url: imageURL)
            } else if let image = entry.thumbnail.flatMap(UIImage.init(data:)) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                icon
            }
        default:
            icon
        }
    }

    private var icon: some View {
        Image(systemName: symbol)
            .font(.title3)
            .foregroundStyle(.tint)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 8))
    }

    private var symbol: String {
        entry.kind.symbol
    }

    private var kindName: String { entry.kind.label }

    private var title: String {
        if let p = entry.previewText, !p.isEmpty { return p }
        return entry.fileName ?? kindName
    }

    private var subtitle: String {
        var parts = [kindName]
        if entry.filePath != nil {
            parts.append(entry.byteSize.formatted(.byteCount(style: .file)))
        }
        parts.append(entry.lastUsed.formatted(.relative(presentation: .named)))
        if !entry.fromThisDevice, let device = entry.deviceName {
            parts.append(device)
        }
        return parts.joined(separator: " · ")
    }
}

extension Kind {
    var symbol: String {
        switch self {
        case .text: "text.alignleft"
        case .link: "link"
        case .color: "paintpalette"
        case .image: "photo"
        case .file: "doc"
        case .unknown: "questionmark.square.dashed"
        }
    }

    var label: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}

/// A small, downsampled thumbnail of an image in `media/`, read off the main thread.
struct Thumbnail: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color(.secondarySystemFill)
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: url) {
            image = await ThumbnailLoader.load(url, maxPixelSize: 132)
        }
    }
}

enum ThumbnailLoader {
    private static let cache = NSCache<NSURL, UIImage>()

    static func load(_ url: URL, maxPixelSize: Int) async -> UIImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        let image = await Task.detached(priority: .utility) { () -> UIImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return nil
            }
            return UIImage(cgImage: cg)
        }.value
        if let image { cache.setObject(image, forKey: url as NSURL) }
        return image
    }
}

extension Color {
    /// `#rrggbb` or `#rrggbbaa`, as stored in `preview_text` for colors.
    init?(hex: String?) {
        guard var s = hex?.trimmingCharacters(in: .whitespaces), s.hasPrefix("#") else { return nil }
        s.removeFirst()
        guard s.count == 6 || s.count == 8, let v = UInt64(s, radix: 16) else { return nil }
        let hasAlpha = s.count == 8
        let rgb = hasAlpha ? v >> 8 : v
        self.init(.sRGB,
                  red: Double((rgb >> 16) & 0xFF) / 255,
                  green: Double((rgb >> 8) & 0xFF) / 255,
                  blue: Double(rgb & 0xFF) / 255,
                  opacity: hasAlpha ? Double(v & 0xFF) / 255 : 1)
    }
}
