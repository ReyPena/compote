import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
import AppKit

/// Renders a real, scannable QR code from a string using CoreImage's
/// `CIFilter.qrCodeGenerator` (NOT a placeholder). Nearest-neighbour scaling
/// keeps the modules crisp; the caller backs it with an opaque light container
/// so translucency never washes out the code (HIG legibility).
struct QRCodeView: View {
    let content: String
    var size: CGFloat = 220

    var body: some View {
        Group {
            if let image = Self.generate(content) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(nsColor: .quaternaryLabelColor))
                    .overlay(Image(systemName: "qrcode").font(.largeTitle).foregroundStyle(.secondary))
            }
        }
        .frame(width: size, height: size)
        // The QR is decorative to a screen reader; the SAS code is the accessible
        // pairing path, so the reader is steered there instead of the image.
        .accessibilityHidden(true)
    }

    /// Generates a QR `NSImage` for `content`. Medium error correction, scaled up
    /// so each module is several device pixels (crisp at display size).
    static func generate(_ content: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(content.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scale: CGFloat = 12
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }

    #if DEBUG
    /// Decodes a generated QR back to its payload via `CIDetector` — used by the
    /// debug snapshot/verification path to assert the rendered code round-trips
    /// through `QrToken.parse`.
    static func decode(_ image: NSImage) -> String? {
        guard let tiff = image.tiffRepresentation, let ci = CIImage(data: tiff) else { return nil }
        let detector = CIDetector(
            ofType: CIDetectorTypeQRCode, context: nil,
            options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        let features = detector?.features(in: ci) ?? []
        return (features.first as? CIQRCodeFeature)?.messageString
    }
    #endif
}
