import ClipletKit
import ImageIO
import SwiftUI

/// One history entry as a rounded square: its preview, with the type at the top left and
/// boards · time · cloud state along the bottom. Images and colors fill the whole square.
/// At the accessibility text sizes it is as wide as it can be and as tall as its text needs.
public struct EntryCard: View {
    let entry: EntrySummary
    let imageURL: URL?
    let boards: [Board]
    let isSelecting: Bool
    let position: Int?
    @Environment(\.dynamicTypeSize) private var textSize

    /// `imageURL`: the file of an image entry, if it is on this device. While `isSelecting`, the card
    /// shows its `position` among the selected ones, or that it isn't one.
    public init(entry: EntrySummary, imageURL: URL?, boards: [Board] = [], isSelecting: Bool = false, position: Int? = nil) {
        self.isSelecting = isSelecting
        self.position = position
        self.entry = entry
        self.imageURL = imageURL
        self.boards = boards
    }

    private static let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)

    public var body: some View {
        card
            .clipShape(Self.shape)
            .overlay {
                if position == nil {
                    Self.shape.strokeBorder(Color.cardBorder, lineWidth: 0.5)
                } else {
                    Self.shape.strokeBorder(.tint, lineWidth: 3)
                }
            }
            .overlay(alignment: .topTrailing) { if isSelecting { mark } }
            .contentShape(Self.shape)
            #if os(iOS)
            .contentShape(.contextMenuPreview, Self.shape)
            #endif
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spokenLabel)
            .accessibilityValue(position.map { "Number \($0)" } ?? "")
            .accessibilityHint(hint)
            .accessibilityAddTraits(position == nil ? [] : .isSelected)
    }

    private var hint: String {
        if isSelecting { return position == nil ? "Selects it" : "Leaves it out of the selection" }
        return entry.needsDownload ? "Downloads it and copies it to the clipboard" : "Copies it to the clipboard"
    }

    /// In place of the button that opens it in full, and as big.
    private var mark: some View {
        Text(position.map(String.init) ?? " ")
            .font(.footnote.weight(.bold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .frame(minWidth: 26, minHeight: 26)
            .background {
                if position == nil {
                    Capsule().fill(.regularMaterial)
                    Capsule().strokeBorder(.secondary, lineWidth: 1.5)
                } else {
                    Capsule().fill(.tint)
                }
            }
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .padding(9)
    }

    private var isLargeText: Bool { textSize.isAccessibilitySize }

    @ViewBuilder
    private var card: some View {
        if isLargeText {
            details
                .frame(maxWidth: .infinity, minHeight: isFilled ? 240 : nil, alignment: .topLeading)
                .background { fill }
                .background(Color.cardBackground)
        } else {
            Color.cardBackground
                .aspectRatio(1, contentMode: .fit)
                .overlay { fill }
                .overlay { details }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            badge(Label { Text(entry.kind.label) } icon: {
                // Blue marks a link; its text isn't, small blue text is too faint on a light card.
                Image(systemName: entry.kind.symbol)
                    .foregroundStyle(entry.kind == .link ? AnyShapeStyle(.tint) : AnyShapeStyle(.foreground))
            }.labelStyle(CompactLabelStyle()))
                .font(.caption.weight(.semibold))
            preview
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if let error = entry.syncError {
                // Only the symbol is orange: orange text is too faint on a light card.
                badge(Label { Text(error).lineLimit(isLargeText ? nil : 2) } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }.labelStyle(CompactLabelStyle()), style: .primary)
                    .font(.caption2)
            }
            badge(footer).font(.caption2)
        }
        .padding(12)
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
                Image(decorative: image, scale: 1).resizable().scaledToFill()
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

    private var cloudThumbnail: CGImage? { entry.thumbnail.flatMap(ThumbnailLoader.decode) }

    @ViewBuilder
    private var preview: some View {
        switch entry.kind {
        case .text, .link:
            Text(entry.title).font(.subheadline).lineLimit(isLargeText ? 8 : nil)
        case .color:
            badge(Text(entry.title).lineLimit(1)).font(.subheadline.monospaced())
        case .image where isFilled:
            Color.clear
        case .image, .file, .unknown:
            VStack(spacing: 8) {
                Image(systemName: entry.kind.symbol).font(.largeTitle).foregroundStyle(.tint)
                Text(entry.title).font(.footnote).lineLimit(isLargeText ? 4 : 2).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Over an image or a color, a label needs its own background to be readable.
    @ViewBuilder
    private func badge(_ content: some View, style: Color = .cardDetails) -> some View {
        if isFilled {
            content
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.regularMaterial, in: Capsule())
        } else {
            content.foregroundStyle(style)
        }
    }

    // MARK: - Details

    /// With the name of the first board, if there is room for it.
    @ViewBuilder
    private var footer: some View {
        if let first = boards.first {
            ViewThatFits(in: .horizontal) {
                footer(boardName: first.name)
                footer(boardName: nil)
            }
        } else {
            footer(boardName: nil)
        }
    }

    private func footer(boardName: String?) -> some View {
        HStack(spacing: 5) {
            ForEach(boards) { board in
                Circle().fill(Color(hex: board.color) ?? .gray).frame(width: 8, height: 8)
                if let boardName, board.id == boards.first?.id { Text(boardName).lineLimit(1) }
            }
            if boardName != nil { Text("·") }
            Text(entry.time).lineLimit(isLargeText ? 2 : 1)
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
        case .synced: ("checkmark.circle", "In the cloud")
        case .remoteOnly: ("arrow.down.circle", "Only in the cloud")
        case .pendingDownload: ("arrow.down.circle", "Downloading")
        }
    }

    /// Everything about the entry, also what doesn't fit in the square.
    private var spokenLabel: String {
        var parts = [entry.kind.label, entry.title]
        if entry.filePath != nil { parts.append(entry.byteSize.formatted(.byteCount(style: .file))) }
        parts.append(entry.time)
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

extension EntrySummary {
    var title: String {
        if let p = previewText, !p.isEmpty { return p }
        return fileName ?? kind.label
    }

    var time: String { lastUsed.formatted(.relative(presentation: .named)) }
}

extension Kind {
    public var symbol: String {
        switch self {
        case .text: "text.alignleft"
        case .link: "link"
        case .color: "paintpalette"
        case .image: "photo"
        case .file: "doc"
        case .unknown: "questionmark.square.dashed"
        }
    }

    public var label: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}

/// A downsampled image from `media/`, read off the main thread. Fills the space it gets.
struct Thumbnail: View {
    let url: URL
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else {
                Color.cardBackground
            }
        }
        .task(id: url) {
            image = await ThumbnailLoader.load(url, maxPixelSize: 700)
        }
    }
}

enum ThumbnailLoader {
    private static let cache = NSCache<NSURL, CGImage>()

    static func load(_ url: URL, maxPixelSize: Int) async -> CGImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        let image = await Task.detached(priority: .utility) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return thumbnail(source, maxPixelSize: maxPixelSize)
        }.value
        if let image { cache.setObject(image, forKey: url as NSURL) }
        return image
    }

    /// The small image that came with a cloud entry.
    static func decode(_ data: Data) -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { thumbnail($0, maxPixelSize: 700) }
    }

    /// Turned the right way up, as its metadata says.
    private static func thumbnail(_ source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

extension Color {
    static var cardBackground: Color {
        #if os(macOS)
        Color(nsColor: .textBackgroundColor).opacity(0.5) // readable over the panel's glass
        #else
        Color(uiColor: .secondarySystemBackground)
        #endif
    }

    /// The type, boards and time on a card. `.secondary` is too faint for text this small.
    static var cardDetails: Color { .primary.opacity(0.7) }

    static var chipBackground: Color {
        #if os(macOS)
        Color(nsColor: .secondarySystemFill)
        #else
        Color(uiColor: .secondarySystemFill)
        #endif
    }

    static var cardBorder: Color {
        #if os(macOS)
        Color(nsColor: .separatorColor)
        #else
        Color(uiColor: .separator).opacity(0.5)
        #endif
    }
}

extension Color {
    /// `#rrggbb` or `#rrggbbaa`, as stored in `preview_text` for colors.
    public init?(hex: String?) {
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
