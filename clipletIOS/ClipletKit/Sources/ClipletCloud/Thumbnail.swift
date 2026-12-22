import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The small image other devices show for a cloud entry before they download it.
enum Thumbnail {
    /// `thumbnail_enc` is limited to 32 KB, nonce and tag included.
    static let maxBytes = 32768 - SpaceCrypto.overhead

    /// A JPEG of the image file, or nil if it isn't a readable image. (The design doc says WebP,
    /// which iOS can't write; every platform reads both.)
    static func make(from url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        for (side, quality) in [(320, 0.7), (240, 0.6), (160, 0.5), (96, 0.4)] {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            if CGImageDestinationFinalize(dest), out.length <= maxBytes { return out as Data }
        }
        return nil
    }
}
