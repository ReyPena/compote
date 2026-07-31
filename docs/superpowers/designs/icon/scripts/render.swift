import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// MARK: - Compote icon renderer (CoreGraphics) — "Merge" mark
// Two rounded forms fusing into one: a portrait PHONE in deeper teal that penetrates
// ~37% into a bare landscape MAC screen (no stand) in lighter cyan-teal, separated by
// a tight ~8px light knockout seam so the interpenetration reads as two devices
// becoming one; a small camera cue on the phone; a single soft gloss at large sizes.
// Frosted-neutral squircle tile.
// Geometry source of truth: docs/superpowers/designs/icon/concepts/merge-app.svg
// (1024 viewBox, SVG top-down coords). Offline, CoreGraphics/ImageIO only.
//
// Usage: swift render.swift <OUT_DIR> [menubar=merge|bridge]

let OUT = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "./out"
let MENUBAR = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "merge"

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
    writeImage(img, path)
}

func writeImage(_ img: CGImage, _ path: String) {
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

// Fill a rounded rect with a diagonal (top-left -> bottom-right) linear gradient,
// matching the SVG's x1=0,y1=0 -> x2=1,y2=1 form gradients. In the CG context the
// image top is at maxY, so top-left = (minX, maxY), bottom-right = (maxX, minY).
func fillDiagGrad(_ c: CGContext, _ rect: CGRect, _ radius: CGFloat,
                  _ c1: CGColor, _ c2: CGColor) {
    c.saveGState()
    c.addPath(roundedRect(rect, radius)); c.clip()
    let g = CGGradient(colorsSpace: srgb(), colors: [c1, c2] as CFArray, locations: [0, 1])!
    c.drawLinearGradient(g, start: CGPoint(x: rect.minX, y: rect.maxY),
                         end: CGPoint(x: rect.maxX, y: rect.minY), options: [])
    c.restoreGState()
}

// Fill a rounded rect with a vertical (top -> bottom) gradient.
func fillVertGrad(_ c: CGContext, _ rect: CGRect, _ radius: CGFloat,
                  _ top: CGColor, _ bottom: CGColor) {
    c.saveGState()
    c.addPath(roundedRect(rect, radius)); c.clip()
    let g = CGGradient(colorsSpace: srgb(), colors: [top, bottom] as CFArray, locations: [0, 1])!
    c.drawLinearGradient(g, start: CGPoint(x: rect.midX, y: rect.maxY),
                         end: CGPoint(x: rect.midX, y: rect.minY), options: [])
    c.restoreGState()
}

// MARK: - The Merge mark, drawn into square art box R (1024 SVG space, flipped Y).
func drawMergeMark(_ c: CGContext, _ R: CGRect) {
    let scale = R.width / 1024.0
    // SVG (top-down) -> CG (bottom-up) mappers within R.
    func PX(_ sx: Double) -> CGFloat { R.minX + CGFloat(sx) * scale }
    func PY(_ sy: Double) -> CGFloat { R.maxY - CGFloat(sy) * scale }   // flip
    func RECT(_ sx: Double, _ sy: Double, _ sw: Double, _ sh: Double) -> CGRect {
        CGRect(x: PX(sx), y: PY(sy + sh), width: CGFloat(sw) * scale, height: CGFloat(sh) * scale)
    }
    func rad(_ v: Double) -> CGFloat { CGFloat(v) * scale }

    let phoneTop = rgba(14, 124, 140, 1)   // #0E7C8C
    let phoneBot = rgba(11, 95, 108, 1)    // #0B5F6C
    let macTop   = rgba(70, 210, 226, 1)   // #46D2E2
    let macBot   = rgba(23, 167, 186, 1)   // #17A7BA

    // --- Mac (bare landscape screen, no stand), behind ---
    fillDiagGrad(c, RECT(302, 462, 500, 300), rad(46), macTop, macBot)   // screen
    // screen inset (subtle white) in the visible lower-right of the Mac
    c.addPath(roundedRect(RECT(456, 520, 306, 188), rad(22)))
    c.setFillColor(rgba(255, 255, 255, 0.16)); c.fillPath()

    // --- Tight light knockout seam so the interpenetration reads as two devices ---
    // Matches the SVG's ground-filled ring; use the tile's neutral vertical grad.
    fillVertGrad(c, RECT(214, 254, 236, 486), rad(64),
                 rgba(241, 245, 246, 1), rgba(224, 231, 233, 1))

    // --- Phone (portrait), in front, deeper teal; lower corner sinks into the Mac ---
    fillDiagGrad(c, RECT(222, 262, 220, 470), rad(56), phoneTop, phoneBot)
    // camera cue
    let camR = rad(11)
    c.addPath(CGPath(ellipseIn: CGRect(x: PX(332) - camR, y: PY(302) - camR,
                                       width: camR * 2, height: camR * 2), transform: nil))
    c.setFillColor(rgba(143, 233, 242, 0.85)); c.fillPath()

    // --- Single soft gloss (large sizes only) ---
    if R.width >= 128 {
        let gR = rad(72)
        c.addPath(CGPath(ellipseIn: CGRect(x: PX(280) - gR, y: PY(330) - gR,
                                           width: gR * 2, height: gR * 2), transform: nil))
        c.setFillColor(rgba(255, 255, 255, 0.10)); c.fillPath()
    }
}

// Frosted-neutral squircle tile (#F1F5F6 -> #E0E7E9) with a subtle top light.
func drawTile(_ c: CGContext, _ rect: CGRect, _ radius: CGFloat) {
    c.saveGState()
    c.addPath(roundedRect(rect, radius)); c.clip()
    // base vertical neutral gradient (top lighter -> bottom slightly darker)
    let grad = CGGradient(colorsSpace: srgb(),
                          colors: [rgba(241, 245, 246, 1), rgba(224, 231, 233, 1)] as CFArray,
                          locations: [0, 1])!
    c.drawLinearGradient(grad, start: CGPoint(x: rect.midX, y: rect.maxY),
                         end: CGPoint(x: rect.midX, y: rect.minY), options: [])
    // subtle top light
    let hl = CGGradient(colorsSpace: srgb(),
                        colors: [rgba(255, 255, 255, 0.30), rgba(255, 255, 255, 0)] as CFArray,
                        locations: [0, 1])!
    c.drawLinearGradient(hl, start: CGPoint(x: rect.midX, y: rect.maxY),
                         end: CGPoint(x: rect.midX, y: rect.maxY - rect.height * 0.50), options: [])
    c.restoreGState()
    // hairline edge
    c.addPath(roundedRect(rect.insetBy(dx: 0.5, dy: 0.5), radius))
    c.setLineWidth(max(1, rect.width * 0.005))
    c.setStrokeColor(rgba(255, 255, 255, 0.40)); c.strokePath()
}

// Full app-icon composite on a transparent canvas (macOS margin + shadow).
func drawAppIcon(_ px: Int, shadow: Bool = true) -> CGContext {
    let c = ctx(px)
    let S = CGFloat(px)
    let inset = S * 0.0977
    let content = CGRect(x: inset, y: inset, width: S - 2 * inset, height: S - 2 * inset)
    let radius = content.width * 0.2246
    if shadow && px >= 128 {
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: -S * 0.012),
                    blur: S * 0.02, color: rgba(0, 0, 0, 0.28))
        c.addPath(roundedRect(content, radius)); c.setFillColor(rgba(0, 0, 0, 1)); c.fillPath()
        c.restoreGState()
    }
    drawTile(c, content, radius)
    drawMergeMark(c, content)
    return c
}

// Rounded-square launcher icon (Android legacy raster fallback).
func drawAndroidLegacy(_ px: Int, round: Bool) -> CGContext {
    let c = ctx(px)
    let S = CGFloat(px)
    let rect = CGRect(x: 0, y: 0, width: S, height: S).insetBy(dx: S * 0.06, dy: S * 0.06)
    let radius = round ? rect.width / 2 : rect.width * 0.235
    drawTile(c, rect, radius)
    drawMergeMark(c, rect)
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

// MARK: - Menu-bar template (monochrome, isTemplate). 44 viewBox, flipped Y.
// Merge silhouette with a negative-space seam knockout.
func drawMenuBarMerge(_ px: Int) -> CGContext {
    let c = ctx(px)
    let S = CGFloat(px)
    let scale = S / 44.0
    func RECT(_ sx: Double, _ sy: Double, _ sw: Double, _ sh: Double) -> CGRect {
        CGRect(x: CGFloat(sx) * scale, y: S - CGFloat(sy + sh) * scale,
               width: CGFloat(sw) * scale, height: CGFloat(sh) * scale)
    }
    c.addPath(roundedRect(RECT(13, 9, 10, 26), 3 * scale))   // phone
    c.addPath(roundedRect(RECT(20, 16, 17, 13), 3 * scale))  // mac
    c.setFillColor(rgba(0, 0, 0, 1)); c.fillPath()
    // seam knockout
    c.setBlendMode(.clear)
    c.addPath(roundedRect(RECT(21.4, 14, 1.8, 18), 0.9 * scale)); c.fillPath()
    c.setBlendMode(.normal)
    return c
}

// Bridge "C + two dots" fallback silhouette (reads at 16px).
func drawMenuBarBridge(_ px: Int) -> CGContext {
    let c = ctx(px)
    let S = CGFloat(px)
    let cx = S * 0.50, cy = S * 0.50
    let r = S * 0.30
    let sw = S * 0.145
    let a1 = 52.0 * .pi / 180.0    // top-right endpoint
    let a2 = 308.0 * .pi / 180.0   // bottom-right endpoint (gap on the right)
    // C arc (CCW from a1 over the left to a2)
    let path = CGMutablePath()
    path.addArc(center: CGPoint(x: cx, y: cy), radius: r,
                startAngle: CGFloat(a1), endAngle: CGFloat(a2), clockwise: false)
    c.addPath(path)
    c.setStrokeColor(rgba(0, 0, 0, 1))
    c.setLineWidth(sw); c.setLineCap(.round)
    c.strokePath()
    // two device dots at the arc endpoints
    let dot = S * 0.115
    for a in [a1, a2] {
        let px0 = cx + r * CGFloat(cos(a)), py0 = cy + r * CGFloat(sin(a))
        c.addPath(CGPath(ellipseIn: CGRect(x: px0 - dot, y: py0 - dot,
                                           width: dot * 2, height: dot * 2), transform: nil))
    }
    c.setFillColor(rgba(0, 0, 0, 1)); c.fillPath()
    return c
}

func drawMenuBar(_ px: Int) -> CGContext {
    MENUBAR == "bridge" ? drawMenuBarBridge(px) : drawMenuBarMerge(px)
}
write(drawMenuBar(18), "\(OUT)/macos/menubar/MenuBarIcon.png")
write(drawMenuBar(36), "\(OUT)/macos/menubar/MenuBarIcon@2x.png")

// Validation previews: real 16px + a 44px, each upscaled (nearest) for eyeballing,
// plus both silhouette candidates so the choice is reviewable.
func upscale(_ src: CGContext, _ to: Int) -> CGImage {
    let img = src.makeImage()!
    let c = ctx(to)
    c.interpolationQuality = .none
    c.draw(img, in: CGRect(x: 0, y: 0, width: to, height: to))
    return c.makeImage()!
}
writeImage(upscale(drawMenuBarMerge(16), 320), "\(OUT)/validate/menubar-merge-16-up.png")
writeImage(upscale(drawMenuBarBridge(16), 320), "\(OUT)/validate/menubar-bridge-16-up.png")
write(drawMenuBarMerge(16), "\(OUT)/validate/menubar-merge-16.png")
write(drawMenuBarBridge(16), "\(OUT)/validate/menubar-bridge-16.png")

// MARK: - Android raster mipmaps (fallback for pre-adaptive launchers)
let dens: [(String, Int)] = [("mdpi", 48), ("hdpi", 72), ("xhdpi", 96), ("xxhdpi", 144), ("xxxhdpi", 192)]
for (d, px) in dens {
    write(drawAndroidLegacy(px, round: false), "\(OUT)/android/mipmap-\(d)/ic_launcher.png")
    write(drawAndroidLegacy(px, round: true),  "\(OUT)/android/mipmap-\(d)/ic_launcher_round.png")
}

// MARK: - Marketing preview (1024 with a soft backdrop)
func drawPreview() -> CGContext {
    let c = ctx(1024)
    c.setFillColor(rgba(238, 240, 244, 1)); c.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
    let icon = drawAppIcon(1024).makeImage()!
    c.draw(icon, in: CGRect(x: 112, y: 112, width: 800, height: 800))
    return c
}
write(drawPreview(), "\(OUT)/preview/compote-icon-preview.png")
// clean app-icon previews for the design review: 512 (store), 128 + 64 (mid-size legibility)
write(drawAppIcon(512), "\(OUT)/preview/compote-merge-512.png")
write(drawAppIcon(128), "\(OUT)/preview/compote-merge-128.png")
write(drawAppIcon(64),  "\(OUT)/preview/compote-merge-64.png")
// 44px menu-bar preview (chosen glyph)
writeImage(upscale(drawMenuBar(44), 176), "\(OUT)/preview/menubar-44.png")
writeImage(upscale(drawMenuBar(16), 176), "\(OUT)/preview/menubar-16.png")

// MARK: - Android adaptive vector paths (108 viewport; mark in the 66dp safe zone)
// SVG mark bounding box incl. seam (1024 space): x[214..802], y[254..762] -> 588 x 508.
func rrPath(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double) -> String {
    let x2 = x + w, y2 = y + h
    func f(_ v: Double) -> String { String(format: "%.3f", v) }
    return "M\(f(x + r)),\(f(y)) H\(f(x2 - r)) A\(f(r)),\(f(r)) 0 0 1 \(f(x2)),\(f(y + r)) "
         + "V\(f(y2 - r)) A\(f(r)),\(f(r)) 0 0 1 \(f(x2 - r)),\(f(y2)) "
         + "H\(f(x + r)) A\(f(r)),\(f(r)) 0 0 1 \(f(x)),\(f(y2 - r)) "
         + "V\(f(y + r)) A\(f(r)),\(f(r)) 0 0 1 \(f(x + r)),\(f(y)) Z"
}
let aScale = 66.0 / 588.0
let cxS = 508.0, cyS = 508.0
func aX(_ sx: Double) -> Double { 54 + (sx - cxS) * aScale }
func aY(_ sy: Double) -> Double { 54 + (sy - cyS) * aScale }   // Android is top-down too
func aRR(_ sx: Double, _ sy: Double, _ sw: Double, _ sh: Double, _ r: Double) -> String {
    rrPath(aX(sx), aY(sy), sw * aScale, sh * aScale, r * aScale)
}
var out = ""
out += "PHONE=\(aRR(222, 262, 220, 470, 56))\n"
out += "MAC_SCREEN=\(aRR(302, 462, 500, 300, 46))\n"
out += "MAC_INSET=\(aRR(456, 520, 306, 188, 22))\n"
out += "KNOCKOUT=\(aRR(214, 254, 236, 486, 64))\n"
// camera: circle center (332,302) r11 -> rounded square r=w/2
out += "CAMERA=\(aRR(332 - 11, 302 - 11, 22, 22, 11))\n"
try? out.write(toFile: "\(OUT)/android-paths.txt", atomically: true, encoding: .utf8)

print("done -> \(OUT)  (menubar=\(MENUBAR))")
