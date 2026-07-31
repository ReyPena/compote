import Foundation
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Hardened decoding of PEER-CONTROLLED image payloads (photo thumbnails, contact avatars).
///
/// SECURITY (M-P1-2): a trusted-but-compromised phone can send a tiny compressed JPEG that DECLARES
/// enormous pixel dimensions (a "decompression bomb"): a ~40 KB payload claiming 30000×30000 px expands
/// to a multi-gigabyte bitmap. `NSImage(data:)` honours the declared size and allocates the full
/// bitmap — on the main actor that beachballs / OOMs the whole UI. The only prior guard was a cap on the
/// *compressed* byte count, which does nothing against a bomb.
///
/// This helper closes that hole by, in order:
///   1. reading the DECLARED pixel dimensions via `CGImageSourceCopyPropertiesAtIndex` WITHOUT decoding
///      any pixels, and rejecting anything larger than `maxSourcePixels` on either side; then
///   2. decoding DOWNSCALED via `CGImageSourceCreateThumbnailAtIndex` (bounded to `maxPixel`), so the
///      resident bitmap is always small regardless of the source's declared size.
///
/// Every entry point is `nonisolated` and does no main-actor work, so callers decode OFF the main actor.
enum SafeImageDecode {
    /// Reject any source image declaring more than this many pixels on either side (decompression-bomb
    /// guard). 4096 comfortably covers a legitimate phone-camera thumbnail/avatar while capping the
    /// worst-case bounded decode far below a UI-hanging allocation.
    static let maxSourcePixels = 4096

    /// Downscale target for photo-grid thumbnails.
    static let thumbnailMaxPixel = 512
    /// Downscale target for contact avatars.
    static let avatarMaxPixel = 96

    /// Decode `data` into an `NSImage` whose largest side is at most `maxPixel`, WITHOUT ever allocating
    /// the full-resolution bitmap. Returns `nil` for empty/undecodable data, an image with no readable
    /// dimensions, or a source declaring more than `maxSourcePixels` on either side (a bomb). Safe to
    /// call off the main actor.
    static func downscaledImage(from data: Data, maxPixel: Int) -> NSImage? {
        guard let (source, width, height) = boundedSource(from: data) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        _ = (width, height)   // dimensions already validated by boundedSource
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    /// Validate + re-encode `data` as a DOWNSCALED JPEG (largest side ≤ `maxPixel`), so the bytes we
    /// keep are guaranteed safe to hand to a later `NSImage(data:)`. Returns `nil` on the same rejection
    /// conditions as `downscaledImage`. Safe to call off the main actor.
    static func sanitizedJPEG(from data: Data, maxPixel: Int) -> Data? {
        guard let image = downscaledImage(from: data, maxPixel: maxPixel),
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [:])
        else { return nil }
        return jpeg
    }

    /// Opens a `CGImageSource` and reads its declared pixel dimensions WITHOUT decoding, rejecting a
    /// decompression bomb before any bitmap is allocated. Returns the source + its declared dimensions.
    private static func boundedSource(from data: Data) -> (CGImageSource, Int, Int)? {
        guard !data.isEmpty else { return nil }
        // `kCGImageSourceShouldCache: false` — reading properties must not eagerly cache a full decode.
        let srcOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, srcOptions as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return nil }
        // Missing dimensions ⇒ reject (a well-formed JPEG/PNG always reports them; we err on the safe side).
        guard let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0,
              width <= maxSourcePixels, height <= maxSourcePixels
        else { return nil }
        return (source, width, height)
    }
}
