import ClipletKit
import ImageIO
import SwiftUI
import UIKit

/// One history entry as a rounded square: its preview, with the type at the top left and
/// boards · time · cloud state along the bottom. Images and colors fill the whole square.
struct EntryCard: View {
    let entry: EntrySummary
    let imageURL: URL?
    var boards: [Board] = []

    private static let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)

    var body: some View {
        Color(.secondarySystemBackground)
            .aspectRatio(1, contentMode: .fit)
            .overlay { fill }
            .overlay {
                VStack(alignment: .leading, spacing: 8) {
                    badge(Label(entry.kind.label, systemImage: entry.kind.symbol).labelStyle(CompactLabelStyle()))
                        .font(.caption.weight(.semibold))
                    preview
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    if let error = entry.syncError {
                        badge(Text(error).lineLimit(2)).font(.caption2).foregroundStyle(.orange)
                    }
                    badge(footer).font(.caption2)
                }
                .padding(12)
            }
            .clipShape(Self.shape)
            .overlay { Self.shape.strokeBorder(Color(.separator).opacity(0.5), lineWidth: 0.5) }
            .contentShape(Self.shape)
            .contentShape(.contextMenuPreview, Self.shape)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spokenLabel)
            .accessibilityHint(entry.needsDownload ? "Downloads it and copies it to the clipboard" : "Copies it to the clipboard")
    }

    // MARK: - Preview

    /// What covers the whole square, behind the labels.
    @ViewBuilder
    private var fill: some View {
        switch entry.kind {
        case .color:
            Color(hex: entry.previewText)
        case .image:
            if let imageURL {
                Thumbnail(url: imageURL)
            } else if let image = cloudThumbnail {
                Image(uiImage: image).resizable().scaledToFill()
            }
        default:
            EmptyView()
        }
    }

    private var isFilled: Bool {
        switch entry.kind {
        case .color: Color(hex: entry.previewText) != nil
        case .image: imageURL != nil || cloudThumbnail != nil
        default: false
        }
    }

    private var cloudThumbnail: UIImage? { entry.thumbnail.flatMap(UIImage.init(data:)) }

    @ViewBuilder
    private var preview: some View {
        switch entry.kind {
        case .text:
            Text(title).font(.subheadline)
        case .link:
            Text(title).font(.subheadline).foregroundStyle(.tint)
        case .color:
            badge(Text(title).lineLimit(1)).font(.subheadline.monospaced())
        case .image where isFilled:
            Color.clear
        case .image, .file, .unknown:
            VStack(spacing: 8) {
                Image(systemName: entry.kind.symbol).font(.largeTitle).foregroundStyle(.tint)
                Text(title).font(.footnote).lineLimit(2).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Over an image or a color, a label needs its own background to be readable.
    @ViewBuilder
    private func badge(_ content: some View) -> some View {
        if isFilled {
            content
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.regularMaterial, in: Capsule())
        } else {
            content.foregroundStyle(.secondary)
        }
    }

    // MARK: - Details

    private var footer: some View {
        HStack(spacing: 5) {
            ForEach(boards) { board in
                Circle().fill(Color(hex: board.color) ?? .gray).frame(width: 8, height: 8)
            }
            Text(time).lineLimit(1)
            if !isFilled { Spacer(minLength: 0) }
            if entry.syncStatus == .pendingDownload {
                ProgressView().controlSize(.mini)
            } else if let cloud {
                Image(systemName: cloud.symbol)
            }
        }
    }

    /// Where the entry is. Nothing for entries that are only on this device, the usual case.
    private var cloud: (symbol: String, label: String)? {
        switch entry.syncStatus {
        case .localOnly, .pendingRemoteDelete: nil
        case .pendingUpload: ("arrow.up.circle", "Waiting to be sent")
        case .synced: ("checkmark.icloud", "In the cloud")
        case .remoteOnly: ("icloud.and.arrow.down", "Only in the cloud")
        case .pendingDownload: ("icloud.and.arrow.down", "Downloading")
        }
    }

    private var title: String {
        if let p = entry.previewText, !p.isEmpty { return p }
        return entry.fileName ?? entry.kind.label
    }

    private var time: String { entry.lastUsed.formatted(.relative(presentation: .named)) }

    /// Everything about the entry, also what doesn't fit in the square.
    private var spokenLabel: String {
        var parts = [entry.kind.label, title]
        if entry.filePath != nil { parts.append(entry.byteSize.formatted(.byteCount(style: .file))) }
        parts.append(time)
        if !entry.fromThisDevice, let device = entry.deviceName { parts.append(device) }
        parts += boards.map { "Board \($0.name)" }
        if let cloud { parts.append(cloud.label) }
        if let error = entry.syncError { parts.append(error) }
        return parts.joined(separator: ", ")
    }
}

private struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
            configuration.title
        }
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

/// A downsampled image from `media/`, read off the main thread. Fills the space it gets.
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
        .task(id: url) {
            image = await ThumbnailLoader.load(url, maxPixelSize: 700)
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
