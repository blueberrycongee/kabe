import CoreGraphics
import CoreText
import Foundation
import KabeCore
@preconcurrency import Metal

struct SceneTextRenderer {
    private struct Style: Equatable {
        let text, font, horizontal, vertical: String
        let size: Float
        let color, shadowColor: SIMD3<Float>
        let width, height: Int
        let shadow: Bool
        let offset: SIMD2<Float>
        let blur: Float
    }
    private var previous: Style?
    private var cached: (any MTLTexture)?
    private var revision: UInt64?
    private var fontDescriptorCache: [String: CTFontDescriptor?] = [:]
    private(set) var rasterizations = 0

    private mutating func resolveFont(named fontSpec: String, pointSize: CGFloat, vfs: (any VirtualFileSystem)?) -> CTFont {
        let trimmed = fontSpec.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, let vfs {
            if let cachedEntry = fontDescriptorCache[trimmed] {
                if let desc = cachedEntry {
                    return CTFontCreateWithFontDescriptor(desc, pointSize, nil)
                }
            } else {
                let candidates = [trimmed, "fonts/\(trimmed)"]
                if let found = candidates.first(where: { vfs.exists($0) }),
                   let fontData = try? vfs.readData(found),
                   let descriptors = CTFontManagerCreateFontDescriptorsFromData(fontData as CFData) as? [CTFontDescriptor],
                   let first = descriptors.first {
                    fontDescriptorCache[trimmed] = first
                    return CTFontCreateWithFontDescriptor(first, pointSize, nil)
                }
                fontDescriptorCache[trimmed] = .some(nil)
            }
        }
        let fallbackName = trimmed.isEmpty ? "Helvetica" : ((trimmed as NSString).lastPathComponent as NSString).deletingPathExtension
        return CTFontCreateWithName((fallbackName.isEmpty ? "Helvetica" : fallbackName) as CFString, pointSize, nil)
    }

    mutating func texture(for layer: SceneLayer, device: any MTLDevice, vfs: (any VirtualFileSystem)? = nil) throws -> any MTLTexture {
        let version = layer.bag.revision
        if version == revision, let cached { return cached }
        let f = layer.bag.fields
        let dim = f.get("size", SIMD2<Float>(512, 128))
        guard dim.x.isFinite, dim.y.isFinite, dim.max() <= 8192 else {
            throw KabeError.resourceLimitExceeded("Text dimensions")
        }
        let rawPointSize = min(Float(2048), max(Float(1), f.get("pointsize", Float(24))))
        let boxWidth = max(1, Int(ceil(dim.x)))
        let boxHeight = max(1, Int(ceil(dim.y)))
        // Wallpaper Engine pointsize maps roughly to 3x canvas pixels when the text box is sized for WPE (height ≈ 4.8× pointsize).
        let effectivePointSize: Float = Float(boxHeight) >= rawPointSize * 3.0 ? min(Float(boxHeight) * 0.85, rawPointSize * 3.0) : rawPointSize
        let s = Style(
            text: layer.text ?? "", font: f.get("font", "Helvetica"),
            horizontal: f.get("horizontalalign", "center"), vertical: f.get("verticalalign", "center"),
            size: effectivePointSize, color: SIMD3(layer.color),
            shadowColor: f.get("shadowcolor", .zero), width: boxWidth, height: boxHeight,
            shadow: f.get("shadow", f.get("shadowenabled", false)), offset: f.get("shadowoffset", [2, -2]),
            blur: f.get("shadowblur", 2))
        if s == previous, let cached { revision = version; return cached }
        let space = CGColorSpaceCreateDeviceRGB()
        let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard
            let context = CGContext(
                data: nil, width: s.width, height: s.height, bitsPerComponent: 8,
                bytesPerRow: s.width * 4, space: space, bitmapInfo: format), let data = context.data
        else {
            throw KabeError.resourceLimitExceeded("Text bitmap")
        }
        func color(_ c: SIMD3<Float>) -> CGColor {
            CGColor(red: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1)
        }
        if s.shadow {
            context.setShadow(
                offset: CGSize(width: CGFloat(s.offset.x), height: CGFloat(s.offset.y)),
                blur: CGFloat(max(0, s.blur)), color: color(s.shadowColor))
        }
        var alignment: CTTextAlignment = s.horizontal == "left" ? .left : s.horizontal == "right" ? .right : .center
        let paragraph = withUnsafePointer(to: &alignment) {
            var setting = CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: $0)
            return CTParagraphStyleCreate(&setting, 1)
        }
        let ctFont = resolveFont(named: s.font, pointSize: CGFloat(s.size), vfs: vfs)
        let attributes: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): ctFont,
            .init(kCTForegroundColorAttributeName as String): color(s.color),
            .init(kCTParagraphStyleAttributeName as String): paragraph
        ]
        let setter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: s.text, attributes: attributes))
        let range = CFRange(location: 0, length: 0)
        let measured = CTFramesetterSuggestFrameSizeWithConstraints(
            setter, range, nil,
            CGSize(width: CGFloat(s.width), height: .greatestFiniteMagnitude), nil)
        let height = min(CGFloat(s.height), ceil(measured.height) + 1), slack = CGFloat(s.height) - height
        let y = s.vertical == "top" ? slack : s.vertical == "bottom" ? 0 : slack / 2
        let path = CGPath(rect: CGRect(x: 0, y: y, width: CGFloat(s.width), height: height), transform: nil)
        CTFrameDraw(CTFramesetterCreateFrame(setter, range, path, nil), context)
        // Every layer texture entering the blend graph uses straight alpha.
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        for i in stride(from: 0, to: s.width * s.height * 4, by: 4) where bytes[i + 3] > 0 && bytes[i + 3] < 255 {
            for k in 0..<3 { bytes[i + k] = UInt8(clamping: Int(bytes[i + k]) * 255 / Int(bytes[i + 3])) }
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: s.width, height: s.height, mipmapped: false)
        d.storageMode = .shared; d.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: d) else { throw KabeError.metalUnavailable }
        texture.replace(
            region: MTLRegionMake2D(0, 0, s.width, s.height), mipmapLevel: 0, withBytes: data, bytesPerRow: s.width * 4)
        cached = texture; previous = s; revision = version; rasterizations += 1
        return texture
    }
}
