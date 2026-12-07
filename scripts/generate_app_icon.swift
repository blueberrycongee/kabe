#!/usr/bin/env swift
import AppKit
import CoreGraphics
import CoreImage
import Foundation

// Renders Kabe's native macOS App Icon:
// True macOS HIG squircle + CoreImage volumetric aurora + real frosted Liquid Glass layered canvas.

let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
let ciContext = CIContext(options: [.workingColorSpace: p3, .outputColorSpace: p3])

func p3Color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: p3, components: [r, g, b, a])!
}

func macOSSquirclePath(in rect: CGRect) -> CGPath {
    // True macOS Big Sur / Sequoia / Tahoe squircle (tight straight edges, smooth 22.37% continuous corners)
    let path = CGMutablePath()
    let r = rect.width * 0.2237
    let x0 = rect.minX, x1 = rect.maxX
    let y0 = rect.minY, y1 = rect.maxY
    let k = r * 1.12
    let c = r * 0.48

    path.move(to: CGPoint(x: x0 + k, y: y1))
    path.addLine(to: CGPoint(x: x1 - k, y: y1))
    path.addCurve(to: CGPoint(x: x1, y: y1 - k), control1: CGPoint(x: x1 - c, y: y1), control2: CGPoint(x: x1, y: y1 - c))
    path.addLine(to: CGPoint(x: x1, y: y0 + k))
    path.addCurve(to: CGPoint(x: x1 - k, y: y0), control1: CGPoint(x: x1, y: y0 + c), control2: CGPoint(x: x1 - c, y: y0))
    path.addLine(to: CGPoint(x: x0 + k, y: y0))
    path.addCurve(to: CGPoint(x: x0, y: y0 + k), control1: CGPoint(x: x0 + c, y: y0), control2: CGPoint(x: x0, y: y0 + c))
    path.addLine(to: CGPoint(x: x0, y: y1 - k))
    path.addCurve(to: CGPoint(x: x0 + k, y: y1), control1: CGPoint(x: x0, y: y1 - c), control2: CGPoint(x: x0 + c, y: y1))
    path.closeSubpath()
    return path
}

func makeContext(_ size: Int) -> CGContext {
    let ctx = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
        space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    return ctx
}

func blurImage(_ image: CGImage, radius: Double) -> CGImage {
    let ci = CIImage(cgImage: image)
        .clampedToExtent()
        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
        .cropped(to: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return ciContext.createCGImage(ci, from: CGRect(x: 0, y: 0, width: image.width, height: image.height))!
}

func radialGlow(_ ctx: CGContext, center: CGPoint, radius: CGFloat, inner: CGColor, outer: CGColor) {
    guard let g = CGGradient(colorsSpace: p3, colors: [inner, outer] as CFArray, locations: [0, 1]) else { return }
    ctx.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [.drawsAfterEndLocation])
}

func renderAuroraBackdrop(size: Int, bodyRect: CGRect) -> CGImage {
    let s = CGFloat(size)
    let rawCtx = makeContext(size)

    // Deep obsidian-sapphire base
    let baseGrad = CGGradient(
        colorsSpace: p3,
        colors: [
            p3Color(0.03, 0.04, 0.11, 1.0),
            p3Color(0.06, 0.08, 0.20, 1.0),
            p3Color(0.02, 0.03, 0.09, 1.0),
        ] as CFArray,
        locations: [0.0, 0.5, 1.0]
    )!
    rawCtx.drawLinearGradient(
        baseGrad,
        start: CGPoint(x: 0, y: s),
        end: CGPoint(x: s, y: 0),
        options: []
    )

    // Rich organic aurora silk curves (to be soft-blurred into volumetric light)
    func drawSilkWave(yFactor: CGFloat, thickness: CGFloat, colors: [CGColor]) {
        let p = CGMutablePath()
        let midY = bodyRect.minY + bodyRect.height * yFactor
        p.move(to: CGPoint(x: -s * 0.1, y: midY - bodyRect.height * 0.20))
        p.addCurve(
            to: CGPoint(x: s * 1.1, y: midY + bodyRect.height * 0.22),
            control1: CGPoint(x: s * 0.34, y: midY + bodyRect.height * 0.38),
            control2: CGPoint(x: s * 0.66, y: midY - bodyRect.height * 0.30)
        )
        p.addLine(to: CGPoint(x: s * 1.1, y: midY + bodyRect.height * 0.22 - thickness))
        p.addCurve(
            to: CGPoint(x: -s * 0.1, y: midY - bodyRect.height * 0.20 - thickness),
            control1: CGPoint(x: s * 0.66, y: midY - bodyRect.height * 0.30 - thickness),
            control2: CGPoint(x: s * 0.34, y: midY + bodyRect.height * 0.38 - thickness)
        )
        p.closeSubpath()

        rawCtx.saveGState()
        rawCtx.addPath(p)
        rawCtx.clip()
        let g = CGGradient(colorsSpace: p3, colors: colors as CFArray, locations: [0.0, 0.5, 1.0])!
        rawCtx.drawLinearGradient(g, start: CGPoint(x: 0, y: 0), end: CGPoint(x: s, y: s), options: [])
        rawCtx.restoreGState()
    }

    // Ambient broad color fields
    radialGlow(rawCtx, center: CGPoint(x: s * 0.20, y: s * 0.80), radius: s * 0.58,
               inner: p3Color(0.24, 0.38, 1.00, 0.85), outer: p3Color(0.24, 0.38, 1.00, 0.0))
    radialGlow(rawCtx, center: CGPoint(x: s * 0.82, y: s * 0.72), radius: s * 0.54,
               inner: p3Color(0.08, 0.88, 0.84, 0.85), outer: p3Color(0.08, 0.88, 0.84, 0.0))
    radialGlow(rawCtx, center: CGPoint(x: s * 0.72, y: s * 0.20), radius: s * 0.56,
               inner: p3Color(1.00, 0.44, 0.22, 0.80), outer: p3Color(1.00, 0.44, 0.22, 0.0))
    radialGlow(rawCtx, center: CGPoint(x: s * 0.24, y: s * 0.22), radius: s * 0.52,
               inner: p3Color(0.68, 0.22, 0.96, 0.78), outer: p3Color(0.68, 0.22, 0.96, 0.0))

    drawSilkWave(
        yFactor: 0.62, thickness: s * 0.22,
        colors: [p3Color(0.42, 0.32, 1.0, 0.90), p3Color(0.10, 0.96, 0.88, 0.95), p3Color(0.32, 0.82, 1.0, 0.85)]
    )
    drawSilkWave(
        yFactor: 0.38, thickness: s * 0.18,
        colors: [p3Color(0.95, 0.28, 0.68, 0.85), p3Color(1.0, 0.62, 0.24, 0.92), p3Color(1.0, 0.86, 0.42, 0.85)]
    )

    // Real CoreImage Gaussian blur turns raw ribbons into silky macOS XDR aurora wallpaper!
    return blurImage(rawCtx.makeImage()!, radius: Double(size) * 0.055)
}

func renderMasterIcon(size: Int = 1024) -> CGImage {
    let s = CGFloat(size)
    let ctx = makeContext(size)
    let inset = s * (100.0 / 1024.0)
    let bodyRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let squircle = macOSSquirclePath(in: bodyRect)

    let aurora = renderAuroraBackdrop(size: size, bodyRect: bodyRect)
    let frostedAurora = blurImage(aurora, radius: Double(size) * 0.035)

    // 1. Ambient macOS Dock drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.016), blur: s * 0.032, color: p3Color(0.0, 0.01, 0.04, 0.44))
    ctx.addPath(squircle)
    ctx.setFillColor(p3Color(0.03, 0.04, 0.10, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Squircle clip + volumetric aurora backdrop
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    ctx.draw(aurora, in: CGRect(x: 0, y: 0, width: s, height: s))

    // Subtle dark vignette at bottom/corners for dramatic contrast & depth
    let vignette = CGGradient(
        colorsSpace: p3,
        colors: [p3Color(0.02, 0.03, 0.08, 0.0), p3Color(0.01, 0.02, 0.06, 0.42)] as CFArray,
        locations: [0.45, 1.0]
    )!
    ctx.drawRadialGradient(
        vignette,
        startCenter: CGPoint(x: bodyRect.midX, y: bodyRect.midY * 1.05),
        startRadius: bodyRect.width * 0.18,
        endCenter: CGPoint(x: bodyRect.midX, y: bodyRect.midY),
        endRadius: bodyRect.width * 0.72,
        options: [.drawsAfterEndLocation]
    )

    // 3. Layered Floating Apple Liquid Glass Wallpaper Frames (Architectural Parallax Depth)
    // Back depth sheet (subtle rotated translucent slate)
    let backW = bodyRect.width * 0.56
    let backH = bodyRect.height * 0.46
    let backRect = CGRect(x: bodyRect.midX - backW * 0.42, y: bodyRect.midY - backH * 0.44, width: backW, height: backH)
    let backPath = CGPath(roundedRect: backRect, cornerWidth: s * 0.062, cornerHeight: s * 0.062, transform: nil)

    ctx.saveGState()
    ctx.translateBy(x: bodyRect.midX, y: bodyRect.midY)
    ctx.rotate(by: -0.105)
    ctx.translateBy(x: -bodyRect.midX, y: -bodyRect.midY)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.020), blur: s * 0.042, color: p3Color(0.0, 0.01, 0.06, 0.48))
    ctx.addPath(backPath)
    ctx.setFillColor(p3Color(0.08, 0.11, 0.24, 0.34))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(backPath)
    ctx.clip()
    ctx.setAlpha(0.55)
    ctx.draw(frostedAurora, in: CGRect(x: 0, y: 0, width: s, height: s))
    ctx.setAlpha(1.0)
    let backTint = CGGradient(
        colorsSpace: p3,
        colors: [p3Color(1, 1, 1, 0.22), p3Color(0.10, 0.14, 0.28, 0.28)] as CFArray,
        locations: [0, 1]
    )!
    ctx.drawLinearGradient(backTint, start: CGPoint(x: backRect.minX, y: backRect.maxY), end: CGPoint(x: backRect.maxX, y: backRect.minY), options: [])
    ctx.restoreGState()

    ctx.addPath(backPath)
    ctx.setStrokeColor(p3Color(0.85, 0.95, 1.0, 0.42))
    ctx.setLineWidth(s * 0.005)
    ctx.strokePath()
    ctx.restoreGState()

    // Front Hero Liquid Glass Frame (centered, crisp frosted glass with luminous flowing energy curve inside)
    let frontW = bodyRect.width * 0.64
    let frontH = bodyRect.height * 0.50
    let frontRect = CGRect(x: bodyRect.midX - frontW * 0.53, y: bodyRect.midY - frontH * 0.51, width: frontW, height: frontH)
    let frontPath = CGPath(roundedRect: frontRect, cornerWidth: s * 0.070, cornerHeight: s * 0.070, transform: nil)

    // Deep realistic glass elevation shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.030), blur: s * 0.060, color: p3Color(0.0, 0.01, 0.05, 0.58))
    ctx.addPath(frontPath)
    ctx.setFillColor(p3Color(0.06, 0.09, 0.18, 0.45))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(frontPath)
    ctx.clip()

    // Frosted refracted backdrop shifted slightly (real glass refraction illusion!)
    ctx.saveGState()
    ctx.setAlpha(0.92)
    ctx.draw(frostedAurora, in: CGRect(x: -s * 0.02, y: s * 0.02, width: s * 1.04, height: s * 1.04))
    ctx.restoreGState()

    // Subtle dark glass base + top specular wash
    let glassOverlay = CGGradient(
        colorsSpace: p3,
        colors: [
            p3Color(1.0, 1.0, 1.0, 0.34),
            p3Color(0.85, 0.94, 1.0, 0.10),
            p3Color(0.04, 0.07, 0.16, 0.30),
        ] as CFArray,
        locations: [0.0, 0.38, 1.0]
    )!
    ctx.drawLinearGradient(
        glassOverlay,
        start: CGPoint(x: frontRect.minX, y: frontRect.maxY),
        end: CGPoint(x: frontRect.maxX, y: frontRect.minY),
        options: []
    )

    // Iconic Minimalist Luminous Motion Emblem inside the glass:
    // Flowing dual-tone silk ribbon wave + glowing faceted spark (clean & unmistakable at 32px!)
    let emblemWave = CGMutablePath()
    let wy = frontRect.midY - frontRect.height * 0.06
    emblemWave.move(to: CGPoint(x: frontRect.minX - 24, y: wy - frontRect.height * 0.16))
    emblemWave.addCurve(
        to: CGPoint(x: frontRect.maxX + 24, y: wy + frontRect.height * 0.24),
        control1: CGPoint(x: frontRect.minX + frontRect.width * 0.34, y: wy + frontRect.height * 0.42),
        control2: CGPoint(x: frontRect.minX + frontRect.width * 0.66, y: wy - frontRect.height * 0.40)
    )
    emblemWave.addLine(to: CGPoint(x: frontRect.maxX + 24, y: frontRect.minY - 24))
    emblemWave.addLine(to: CGPoint(x: frontRect.minX - 24, y: frontRect.minY - 24))
    emblemWave.closeSubpath()

    ctx.saveGState()
    ctx.addPath(emblemWave)
    ctx.clip()
    let waveGrad = CGGradient(
        colorsSpace: p3,
        colors: [
            p3Color(0.18, 0.98, 0.92, 0.72),
            p3Color(0.36, 0.62, 1.00, 0.62),
            p3Color(1.00, 0.58, 0.30, 0.76),
        ] as CFArray,
        locations: [0.0, 0.50, 1.0]
    )!
    ctx.drawLinearGradient(
        waveGrad,
        start: CGPoint(x: frontRect.minX, y: frontRect.midY),
        end: CGPoint(x: frontRect.maxX, y: frontRect.minY),
        options: []
    )
    ctx.restoreGState()

    // Crisp luminous silk crest line
    let crest = CGMutablePath()
    crest.move(to: CGPoint(x: frontRect.minX - 24, y: wy - frontRect.height * 0.16))
    crest.addCurve(
        to: CGPoint(x: frontRect.maxX + 24, y: wy + frontRect.height * 0.24),
        control1: CGPoint(x: frontRect.minX + frontRect.width * 0.34, y: wy + frontRect.height * 0.42),
        control2: CGPoint(x: frontRect.minX + frontRect.width * 0.66, y: wy - frontRect.height * 0.40)
    )
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: s * 0.022, color: p3Color(0.65, 1.0, 0.98, 0.95))
    ctx.addPath(crest)
    ctx.setStrokeColor(p3Color(1.0, 1.0, 1.0, 0.92))
    ctx.setLineWidth(s * 0.0085)
    ctx.strokePath()
    ctx.restoreGState()

    // Crisp 4-point luminous star-prism (evoking GPU shader / live magic, reads razor-sharp at 32px!)
    let starCenter = CGPoint(x: frontRect.minX + frontRect.width * 0.70, y: frontRect.minY + frontRect.height * 0.68)
    let starR = s * 0.068
    radialGlow(ctx, center: starCenter, radius: starR * 2.8,
               inner: p3Color(1.0, 0.97, 0.88, 0.85), outer: p3Color(1.0, 0.80, 0.45, 0.0))

    let star = CGMutablePath()
    let innerR = starR * 0.24
    star.move(to: CGPoint(x: starCenter.x, y: starCenter.y + starR))
    star.addQuadCurve(to: CGPoint(x: starCenter.x + starR, y: starCenter.y), control: CGPoint(x: starCenter.x + innerR, y: starCenter.y + innerR))
    star.addQuadCurve(to: CGPoint(x: starCenter.x, y: starCenter.y - starR), control: CGPoint(x: starCenter.x + innerR, y: starCenter.y - innerR))
    star.addQuadCurve(to: CGPoint(x: starCenter.x - starR, y: starCenter.y), control: CGPoint(x: starCenter.x - innerR, y: starCenter.y - innerR))
    star.addQuadCurve(to: CGPoint(x: starCenter.x, y: starCenter.y + starR), control: CGPoint(x: starCenter.x - innerR, y: starCenter.y + innerR))
    star.closeSubpath()

    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: s * 0.018, color: p3Color(1.0, 0.98, 0.92, 0.95))
    ctx.addPath(star)
    ctx.setFillColor(p3Color(1.0, 0.995, 0.98, 0.98))
    ctx.fillPath()
    ctx.restoreGState()

    // Top-left crisp specular glass highlight band
    let sheen = CGGradient(
        colorsSpace: p3,
        colors: [p3Color(1, 1, 1, 0.36), p3Color(1, 1, 1, 0.0)] as CFArray,
        locations: [0, 1]
    )!
    ctx.drawLinearGradient(
        sheen,
        start: CGPoint(x: frontRect.minX, y: frontRect.maxY),
        end: CGPoint(x: frontRect.minX + frontRect.width * 0.48, y: frontRect.minY + frontRect.height * 0.46),
        options: []
    )
    ctx.restoreGState()

    // Liquid Glass luminous specular rim on front canvas
    ctx.saveGState()
    ctx.addPath(frontPath)
    ctx.setLineWidth(s * 0.0085)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let rimGrad = CGGradient(
        colorsSpace: p3,
        colors: [
            p3Color(1.0, 1.0, 1.0, 0.95),
            p3Color(0.68, 0.94, 1.0, 0.50),
            p3Color(1.0, 0.82, 0.62, 0.65),
        ] as CFArray,
        locations: [0.0, 0.52, 1.0]
    )!
    ctx.drawLinearGradient(
        rimGrad,
        start: CGPoint(x: frontRect.minX, y: frontRect.maxY),
        end: CGPoint(x: frontRect.maxX, y: frontRect.minY),
        options: []
    )
    ctx.restoreGState()

    // Subtle Apple outer glass bevel on the squircle
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.setLineWidth(s * 0.0065)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let outerRim = CGGradient(
        colorsSpace: p3,
        colors: [
            p3Color(1.0, 1.0, 1.0, 0.46),
            p3Color(0.70, 0.86, 1.0, 0.14),
            p3Color(1.0, 1.0, 1.0, 0.24),
        ] as CFArray,
        locations: [0.0, 0.5, 1.0]
    )!
    ctx.drawLinearGradient(
        outerRim,
        start: CGPoint(x: bodyRect.midX, y: bodyRect.maxY),
        end: CGPoint(x: bodyRect.midX, y: bodyRect.minY),
        options: []
    )
    ctx.restoreGState()

    ctx.restoreGState()
    return ctx.makeImage()!
}

func savePNG(_ image: CGImage, size: Int, to url: URL) throws {
    let dstImage: CGImage
    if image.width == size && image.height == size {
        dstImage = image
    } else {
        let ctx = makeContext(size)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        dstImage = ctx.makeImage()!
    }
    let rep = NSBitmapImageRep(cgImage: dstImage)
    try rep.representation(using: .png, properties: [:])!.write(to: url, options: .atomic)
}

func renderPreviewSheet(master: CGImage, to url: URL) throws {
    let w = 1200, h = 640
    let ctx = makeContext(w)
    // Use custom rectangular context
    let rectCtx = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    rectCtx.interpolationQuality = .high
    _ = ctx

    rectCtx.setFillColor(p3Color(0.09, 0.10, 0.13, 1.0))
    rectCtx.fill(CGRect(x: 0, y: 0, width: 600, height: h))
    rectCtx.setFillColor(p3Color(0.93, 0.94, 0.96, 1.0))
    rectCtx.fill(CGRect(x: 600, y: 0, width: 600, height: h))

    rectCtx.draw(master, in: CGRect(x: 108, y: 210, width: 384, height: 384))
    rectCtx.draw(master, in: CGRect(x: 120, y: 50, width: 128, height: 128))
    rectCtx.draw(master, in: CGRect(x: 280, y: 82, width: 64, height: 64))
    rectCtx.draw(master, in: CGRect(x: 376, y: 98, width: 32, height: 32))

    rectCtx.draw(master, in: CGRect(x: 708, y: 210, width: 384, height: 384))
    rectCtx.draw(master, in: CGRect(x: 720, y: 50, width: 128, height: 128))
    rectCtx.draw(master, in: CGRect(x: 880, y: 82, width: 64, height: 64))
    rectCtx.draw(master, in: CGRect(x: 976, y: 98, width: 32, height: 32))

    let rep = NSBitmapImageRep(cgImage: rectCtx.makeImage()!)
    try rep.representation(using: .png, properties: [:])!.write(to: url, options: .atomic)
}

let repoRoot = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : FileManager.default.currentDirectoryPath)
let resourcesDir = repoRoot.appendingPathComponent("Resources")
let xcassetsDir = resourcesDir.appendingPathComponent("Assets.xcassets")
let appIconSetDir = xcassetsDir.appendingPathComponent("AppIcon.appiconset")
let iconsetTmpDir = URL(fileURLWithPath: "/tmp/Kabe.iconset")

let fm = FileManager.default
try fm.createDirectory(at: appIconSetDir, withIntermediateDirectories: true)
try? fm.removeItem(at: iconsetTmpDir)
try fm.createDirectory(at: iconsetTmpDir, withIntermediateDirectories: true)

let master = renderMasterIcon(size: 1024)

let entries: [(name: String, pt: String, scale: String, px: Int)] = [
    ("icon_16x16.png", "16x16", "1x", 16),
    ("icon_16x16@2x.png", "16x16", "2x", 32),
    ("icon_32x32.png", "32x32", "1x", 32),
    ("icon_32x32@2x.png", "32x32", "2x", 64),
    ("icon_128x128.png", "128x128", "1x", 128),
    ("icon_128x128@2x.png", "128x128", "2x", 256),
    ("icon_256x256.png", "256x256", "1x", 256),
    ("icon_256x256@2x.png", "256x256", "2x", 512),
    ("icon_512x512.png", "512x512", "1x", 512),
    ("icon_512x512@2x.png", "512x512", "2x", 1024),
]

for e in entries {
    try savePNG(master, size: e.px, to: appIconSetDir.appendingPathComponent(e.name))
    try savePNG(master, size: e.px, to: iconsetTmpDir.appendingPathComponent(e.name))
}

let rootContents = """
{
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
"""
try rootContents.write(to: xcassetsDir.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)

let imagesJSON = entries.map { e in
    """
        {
          "filename" : "\(e.name)",
          "idiom" : "mac",
          "scale" : "\(e.scale)",
          "size" : "\(e.pt)"
        }
    """
}.joined(separator: ",\n")

let appIconContents = """
{
  "images" : [
\(imagesJSON)
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
"""
try appIconContents.write(to: appIconSetDir.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetTmpDir.path, "-o", resourcesDir.appendingPathComponent("AppIcon.icns").path]
try proc.run()
proc.waitUntilExit()
guard proc.terminationStatus == 0 else {
    fputs("iconutil failed\n", stderr)
    exit(1)
}

try renderPreviewSheet(master: master, to: URL(fileURLWithPath: "/tmp/kabe-icon-preview.png"))
print("Generated v2 Apple Liquid Glass AppIcon.appiconset, AppIcon.icns, and /tmp/kabe-icon-preview.png")
