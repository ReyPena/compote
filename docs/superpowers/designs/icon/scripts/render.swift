import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// MARK: - Compote icon renderer (CoreGraphics)
// Draws the neutral frosted-glass mark: two overlapping rounded squares whose
// overlap brightens into a luminous "seam" — two forms preserved into one.
// Slate ground, one luminance accent, quiet everywhere else.

let OUT = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "./out"

func srgb() -> CGColorSpace { CGColorSpace(name: CGColorSpace.sRGB)! }

func ctx(_ px: Int) -> CGContext {
    let c = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8,
                      bytesPerRow: 0, space: srgb(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.setAllowsAntialiasing(true)
    c.interpolationQuality = .high
    return c
}

func write(_ c: CGContext, _ path: String) {
    let img = c.makeImage()!
    let url = URL(fileURLWithPath: path)
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                             withIntermediateDirectories: true)
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, img, nil)
    CGImageDestinationFinalize(dest)
}

func rgba(_ r: Double, _ g: Double, _ b: Double, _ a: Double) -> CGColor {
    CGColor(colorSpace: srgb(), components: [CGFloat(r/255), CGFloat(g/255), CGFloat(b/255), CGFloat(a)])!
}

func roundedRect(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

// The two-square mark, drawn frosted (translucent white) on a slate ground.
// `R` is the square art box the mark fills.
func drawMark(_ c: CGContext, _ R: CGRect) {
    let w = R.width
    let s = 0.60 * w
    let cr = 0.34 * s
    let off = 0.135 * w
    let a = CGRect(x: R.midX - off - s/2, y: R.midY - off - s/2, width: s, height: s)
    let b = CGRect(x: R.midX + off - s/2, y: R.midY + off - s/2, width: s, height: s)
    let pa = roundedRect(a, cr), pb = roundedRect(b, cr)

    // Frosted fills (overlap brightens naturally via alpha compositing).
    c.addPath(pa); c.setFillColor(rgba(255,255,255,0.22)); c.fillPath()
    c.addPath(pb); c.setFillColor(rgba(255,255,255,0.15)); c.fillPath()

    // Luminous seam: the exact intersection, the one accent.
    c.saveGState()
    c.addPath(pa); c.clip()
    c.addPath(pb); c.setFillColor(rgba(228,234,242,0.92)); c.fillPath()
    c.restoreGState()

    // Glass hairlines.
    c.setLineWidth(max(1, 0.015 * w))
    c.addPath(pa); c.setStrokeColor(rgba(255,255,255,0.58)); c.strokePath()
    c.addPath(pb); c.setStrokeColor(rgba(255,255,255,0.42)); c.strokePath()
}

// Monochrome silhouette for template / themed use: two outlines + solid seam,
// all in one color (alpha carries the shape; system tints it).
func drawMarkMono(_ c: CGContext, _ R: CGRect, _ color: CGColor) {
    let w = R.width
    let s = 0.60 * w
    let cr = 0.34 * s
    let off = 0.135 * w
    let a = CGRect(x: R.midX - off - s/2, y: R.midY - off - s/2, width: s, height: s)
    let b = CGRect(x: R.midX + off - s/2, y: R.midY + off - s/2, width: s, height: s)
    let pa = roundedRect(a, cr), pb = roundedRect(b, cr)
    // solid seam
    c.saveGState(); c.addPath(pa); c.clip()
    c.addPath(pb); c.setFillColor(color); c.fillPath(); c.restoreGState()
    // outlines
    c.setLineWidth(max(1.2, 0.085 * w))
    c.setLineJoin(.round)
    c.addPath(pa); c.setStrokeColor(color); c.strokePath()
    c.addPath(pb); c.setStrokeColor(color); c.strokePath()
}

// Slate frosted-glass tile with a soft top highlight + hairline edge.
func drawTile(_ c: CGContext, _ rect: CGRect, _ radius: CGFloat) {
    c.saveGState()
    let clip = roundedRect(rect, radius)
    c.addPath(clip); c.clip()
    // vertical slate gradient (top lighter → bottom darker)
    let grad = CGGradient(colorsSpace: srgb(),
                          colors: [rgba(69,82,95,1), rgba(34,43,54,1)] as CFArray,
                          locations: [0, 1])!
    c.drawLinearGradient(grad, start: CGPoint(x: rect.midX, y: rect.maxY),
                         end: CGPoint(x: rect.midX, y: rect.minY), options: [])
    // top inner highlight
    let hl = CGGradient(colorsSpace: srgb(),
                        colors: [rgba(255,255,255,0.14), rgba(255,255,255,0)] as CFArray,
                        locations: [0, 1])!
    c.drawLinearGradient(hl, start: CGPoint(x: rect.midX, y: rect.maxY),
                         end: CGPoint(x: rect.midX, y: rect.maxY - rect.height*0.42), options: [])
    c.restoreGState()
    // hairline edge
    c.addPath(roundedRect(rect.insetBy(dx: 0.5, dy: 0.5), radius))
    c.setLineWidth(max(1, rect.width*0.006))
    c.setStrokeColor(rgba(255,255,255,0.22)); c.strokePath()
}

// Full app-icon composite on a transparent canvas (macOS-style margin + shadow).
func drawAppIcon(_ px: Int, shadow: Bool = true) -> CGContext {
    let c = ctx(px)
    let S = CGFloat(px)
    let inset = S * 0.0977
    let content = CGRect(x: inset, y: inset, width: S - 2*inset, height: S - 2*inset)
    let radius = content.width * 0.2246
    if shadow && px >= 128 {
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: -S*0.012),
                    blur: S*0.02, color: rgba(0,0,0,0.35))
        c.addPath(roundedRect(content, radius)); c.setFillColor(rgba(0,0,0,1)); c.fillPath()
        c.restoreGState()
    }
    drawTile(c, content, radius)
    let markSide = content.width * 0.62
    let mark = CGRect(x: content.midX - markSide/2, y: content.midY - markSide/2,
                      width: markSide, height: markSide)
    drawMark(c, mark)
    return c
}

// Rounded-square launcher icon (Android legacy): fill the whole canvas tile.
func drawAndroidLegacy(_ px: Int, round: Bool) -> CGContext {
    let c = ctx(px)
    let S = CGFloat(px)
    let rect = CGRect(x: 0, y: 0, width: S, height: S).insetBy(dx: S*0.06, dy: S*0.06)
    let radius = round ? rect.width/2 : rect.width*0.235
    drawTile(c, rect, radius)
    let markSide = rect.width * 0.60
    let mark = CGRect(x: rect.midX - markSide/2, y: rect.midY - markSide/2,
                      width: markSide, height: markSide)
    drawMark(c, mark)
    return c
}

// MARK: - macOS AppIcon.appiconset
let macSizes: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, px) in macSizes {
    write(drawAppIcon(px), "\(OUT)/macos/appicon/\(name).png")
}

// MARK: - Menu-bar template (monochrome, isTemplate); pt ~ 18
func drawMenuBar(_ px: Int) -> CGContext {
    let c = ctx(px)
    let S = CGFloat(px)
    let mark = CGRect(x: S*0.06, y: S*0.06, width: S*0.88, height: S*0.88)
    drawMarkMono(c, mark, rgba(0,0,0,1))
    return c
}
write(drawMenuBar(18), "\(OUT)/macos/menubar/MenuBarIcon.png")
write(drawMenuBar(36), "\(OUT)/macos/menubar/MenuBarIcon@2x.png")

// MARK: - Android raster mipmaps (fallback for pre-adaptive launchers)
let dens: [(String, Int)] = [("mdpi",48),("hdpi",72),("xhdpi",96),("xxhdpi",144),("xxxhdpi",192)]
for (d, px) in dens {
    write(drawAndroidLegacy(px, round: false), "\(OUT)/android/mipmap-\(d)/ic_launcher.png")
    write(drawAndroidLegacy(px, round: true),  "\(OUT)/android/mipmap-\(d)/ic_launcher_round.png")
}

// MARK: - Preview (marketing 1024 with a soft backdrop)
func drawPreview() -> CGContext {
    let c = ctx(1024)
    c.setFillColor(rgba(238,240,244,1)); c.fill(CGRect(x:0,y:0,width:1024,height:1024))
    let icon = drawAppIcon(1024).makeImage()!
    c.draw(icon, in: CGRect(x: 112, y: 112, width: 800, height: 800))
    return c
}
write(drawPreview(), "\(OUT)/preview/compote-icon-preview.png")

// MARK: - emit rounded-rect path data (108 viewport) for Android vector drawables
func rrPath(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double) -> String {
    let x2 = x+w, y2 = y+h
    func f(_ v: Double) -> String { String(format: "%.3f", v) }
    return "M\(f(x+r)),\(f(y)) H\(f(x2-r)) A\(f(r)),\(f(r)) 0 0 1 \(f(x2)),\(f(y+r)) "
         + "V\(f(y2-r)) A\(f(r)),\(f(r)) 0 0 1 \(f(x2-r)),\(f(y2)) "
         + "H\(f(x+r)) A\(f(r)),\(f(r)) 0 0 1 \(f(x)),\(f(y2-r)) "
         + "V\(f(y+r)) A\(f(r)),\(f(r)) 0 0 1 \(f(x+r)),\(f(y)) Z"
}
// 108 viewport, mark centered in the 66dp safe zone.
let W = 66.0, cx = 54.0
let s = 0.60*W, cr = 0.34*s, off = 0.135*W
let ax = cx - off - s/2, ay = cx - off - s/2
let bx = cx + off - s/2, by = cx + off - s/2
let center = cx - (s-2*off)/2, cs = s-2*off, ccr = 0.34*cs
var out = "PATH_A=\(rrPath(ax,ay,s,s,cr))\n"
out    += "PATH_B=\(rrPath(bx,by,s,s,cr))\n"
out    += "PATH_SEAM=\(rrPath(center,center,cs,cs,ccr))\n"
try? out.write(toFile: "\(OUT)/android-paths.txt", atomically: true, encoding: .utf8)

print("done -> \(OUT)")
